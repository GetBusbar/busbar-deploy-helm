#!/bin/sh
# Publishes the chart to the Helm repository served from the Busbar downloads bucket at
# https://getbusbar.com/helm (index: /helm/index.yaml, charts: /helm/busbar-<version>.tgz).
#
# Runs only for a protected tag chart-vX.Y.Z whose commit is on main and whose version is the one in
# charts/busbar/Chart.yaml. It packages the chart, merges the new entry into the served index (earlier
# releases stay as they are) and uploads busbar-<version>.tgz, then the index, through the site Worker's
# keyless /download-upload/helm/ route, authorised by the job's GitLab id_token (BUSBAR_DL_TOKEN, audience
# https://getbusbar.com/download; no R2 key, no stored secret). A version is published once.
#
# The first publish also backfills the charts GitHub Pages used to serve (docs/index.yaml, up to 0.2.10, GitHub
# release assets): each is fetched from its release URL, checked against the index digest, uploaded once, and its
# index entry is rewritten to the R2 URL, so the new repository carries every release.
#
# Needs: helm, curl and git on PATH; BUSBAR_DL_TOKEN. HELM_REPO_URL / HELM_UPLOAD_URL / CURL exist for the tests.
set -eu

fail() { echo "publish_chart: $*" >&2; exit 1; }

[ "${CI_COMMIT_REF_PROTECTED:-}" = "true" ] || fail "refusing: the ref is not protected"
tag=${CI_COMMIT_TAG:-}
[ -n "$tag" ] || fail "refusing: not a tag pipeline (a protected chart-vX.Y.Z tag is required)"
case "$tag" in
  chart-v*) version=${tag#chart-v} ;;
  *) fail "refusing: tag '$tag' is not chart-vX.Y.Z" ;;
esac
printf '%s\n' "$version" | grep -Eq '^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$' \
  || fail "refusing: tag '$tag' is not chart-vX.Y.Z"

root=$(git rev-parse --show-toplevel)
chart_version=$(sed -n 's/^version:[[:space:]]*//p' "$root/charts/busbar/Chart.yaml" | head -n 1 | sed -E 's/^"(.*)"$/\1/; s/^'\''(.*)'\''$/\1/')
[ "$chart_version" = "$version" ] || fail "refusing: tag says $version but charts/busbar/Chart.yaml says '$chart_version'"

remote=${PUBLISH_REMOTE:-origin}
if [ -n "${CI_JOB_TOKEN:-}" ]; then
  # Scope the job token header strictly to the target HTTP(S) remote URL, never globally or in argv.
  remote_url=$(git -C "$root" remote get-url "$remote" 2>/dev/null || true)
  case "$remote_url" in
    http://*|https://*)
      auth=$(printf 'gitlab-ci-token:%s' "$CI_JOB_TOKEN" | base64 | tr -d '\n')
      export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="http.$remote_url.extraHeader" GIT_CONFIG_VALUE_0="Authorization: Basic $auth"
      ;;
  esac
fi
git -C "$root" fetch --quiet "$remote" "+refs/heads/main:refs/remotes/$remote/main"
git -C "$root" merge-base --is-ancestor HEAD "refs/remotes/$remote/main" \
  || fail "refusing: the tagged commit is not on main (charts are published from final, main-reachable tags only)"

[ -n "${BUSBAR_DL_TOKEN:-}" ] || fail "refusing: no BUSBAR_DL_TOKEN (the job needs id_tokens BUSBAR_DL_TOKEN, audience https://getbusbar.com/download)"
base=${HELM_REPO_URL:-https://getbusbar.com/helm}
upload=${HELM_UPLOAD_URL:-https://getbusbar.com/download-upload/helm}
curl=${CURL:-curl}

out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
# The bearer token goes in a header file, never in argv.
printf 'Authorization: Bearer %s\n' "$BUSBAR_DL_TOKEN" > "$out/auth"
chmod 600 "$out/auth"

# put <name> <file>: one write-once PUT with its sha256 (R2 checks the body against it).
put() {
  sum=$(shasum -a 256 "$2" | cut -d' ' -f1)
  put_rc=0
  put_code=$("$curl" --fail --silent --show-error --output /dev/null --write-out '%{http_code}' \
    -X PUT -H "@$out/auth" -H "x-busbar-sha256: $sum" \
    -H 'content-type: application/octet-stream' --data-binary "@$2" "$upload/$1") || put_rc=$?
  [ "$put_rc" -eq 0 ] || fail "upload of $1 failed (curl exit $put_rc, HTTP ${put_code:-000})"
  case "$put_code" in
    2??) ;;
    *) fail "upload of $1 returned unexpected HTTP $put_code" ;;
  esac
}
# status <url>: the HTTP status of a GET (000 when unreachable).
status() { "$curl" --silent --output /dev/null --write-out '%{http_code}' --location "$1" 2>/dev/null || true; }

helm package "$root/charts/busbar" --destination "$out" >/dev/null
[ -f "$out/busbar-$version.tgz" ] || fail "helm package did not produce busbar-$version.tgz"

[ "$(status "$base/busbar-$version.tgz")" != "200" ] || fail "refusing: chart $version is already published"

mkdir "$out/pkg" "$out/old"
curl_rc=0
code=$("$curl" --silent --output "$out/old/index.yaml" --write-out '%{http_code}' --location "$base/index.yaml" 2>/dev/null) || curl_rc=$?
[ "$curl_rc" -eq 0 ] || fail "cannot read $base/index.yaml (curl exit $curl_rc, HTTP ${code:-000})"
case "$code" in
  200) ;;
  404)
    # First publish: backfill the GitHub-hosted charts (digest-checked) and carry their entries over.
    rm -f "$out/old/index.yaml"
    awk '/^[[:space:]]+digest:/ {d=$2} /^[[:space:]]+version:/ {v=$2; gsub(/"/, "", v); print d, "https://github.com/GetBusbar/busbar-deploy-helm/releases/download/busbar-" v "/busbar-" v ".tgz"}' "$root/docs/index.yaml" > "$out/backfill"
    [ -s "$out/backfill" ] || fail "no charts to backfill in docs/index.yaml"
    while read -r digest url; do
      name=${url##*/}
      [ "$(status "$base/$name")" != "200" ] || continue # already uploaded by an interrupted run
      "$curl" --fail --silent --show-error --location -o "$out/old/$name" "$url" || fail "backfill: cannot fetch $url"
      [ "$(shasum -a 256 "$out/old/$name" | cut -d' ' -f1)" = "$digest" ] || fail "backfill: $name does not match its index digest"
      put "$name" "$out/old/$name"
    done < "$out/backfill"
    sed "s#https://getbusbar.com/helm/#$base/#g" "$root/docs/index.yaml" > "$out/old/index.yaml"
    ;;
  *) fail "cannot read $base/index.yaml (HTTP $code)" ;;
esac
if grep -Eq "^[[:space:]]+version:[[:space:]]+\"?$version\"?\$" "$out/old/index.yaml"; then
  fail "refusing: chart $version is already published"
fi

mv "$out/busbar-$version.tgz" "$out/pkg/"
helm repo index "$out/pkg" --url "$base" --merge "$out/old/index.yaml"
# The chart first, then the index that points at it.
put "busbar-$version.tgz" "$out/pkg/busbar-$version.tgz"
put index.yaml "$out/pkg/index.yaml"
echo "published busbar chart $version to $base"
