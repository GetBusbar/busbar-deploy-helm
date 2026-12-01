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
# Needs: helm, curl, git, jq, ruby, tar and shasum on PATH; BUSBAR_DL_TOKEN.
# HELM_REPO_URL, HELM_UPLOAD_URL, CURL and VERIFY_IMAGE_BIN support the test harness.
set -eu

# In CI (outside local harness overrides), lock PATH to the per-job verified tools dir plus
# read-only system directories so an unprotected job on the same host cannot shadow curl/ruby/git.
if [ -n "${CI:-}" ] && [ -z "${HELM_REPO_URL:-}" ] && [ -z "${CURL:-}" ]; then
  _sys_path="/usr/bin:/bin:/usr/sbin:/sbin"
  if [ -n "${chart_tools:-}" ]; then
    PATH="$chart_tools/darwin-arm64:$chart_tools/linux-arm64:$_sys_path"
  else
    PATH="$_sys_path"
  fi
  export PATH
fi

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

command -v ruby >/dev/null 2>&1 || fail "ruby is required to parse chart YAML"
yaml_json() {
  ruby -rdate -rtime -ryaml -rjson -e 'puts JSON.generate(YAML.safe_load(STDIN.read, permitted_classes: [Date, Time], aliases: true))'
}

root=$(git rev-parse --show-toplevel)
metadata=$(yaml_json < "$root/charts/busbar/Chart.yaml") || fail "cannot parse charts/busbar/Chart.yaml"
chart_version=$(printf '%s\n' "$metadata" | jq -er '.version | strings') \
  || fail "cannot read version from charts/busbar/Chart.yaml"
[ "$chart_version" = "$version" ] || fail "refusing: tag says $version but charts/busbar/Chart.yaml says '$chart_version'"
command -v helm >/dev/null 2>&1 || fail "helm is required to package the chart"
helm_sign_key=${HELM_SIGN_KEY:-}
helm_sign_keyring=${HELM_SIGN_KEYRING:-}
if [ -n "$helm_sign_key" ] || [ -n "$helm_sign_keyring" ]; then
  [ -n "$helm_sign_key" ] && [ -n "$helm_sign_keyring" ] \
    || fail "refusing: HELM_SIGN_KEY and HELM_SIGN_KEYRING must both be set to sign the chart"
  [ -f "$helm_sign_keyring" ] || fail "refusing: HELM_SIGN_KEYRING file '$helm_sign_keyring' does not exist"
fi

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
verify_image=${VERIFY_IMAGE_BIN:-"$root/scripts/ci/verify-image.sh"}

out=$(mktemp -d "${TMPDIR:-/tmp}/chart-tools.${CI_JOB_ID:-local}.publish.XXXXXX")
chmod 700 "$out"
trap 'rm -rf "$out"' EXIT
trap 'exit 1' INT TERM HUP
# The bearer token goes in a header file, never in argv.
printf 'Authorization: Bearer %s\n' "$BUSBAR_DL_TOKEN" > "$out/auth"
chmod 600 "$out/auth"

request() {
  "$curl" --disable --connect-timeout 10 --max-time 120 --silent --show-error "$@"
}

# put <name> <file>: one write-once PUT with its sha256 (R2 checks the body against it).
put() {
  sum=$(shasum -a 256 "$2" | cut -d' ' -f1)
  put_rc=0
  put_code=$(request --fail --output /dev/null --write-out '%{http_code}' \
    -X PUT -H "@$out/auth" -H "x-busbar-sha256: $sum" \
    -H 'content-type: application/octet-stream' --data-binary "@$2" "$upload/$1") || put_rc=$?
  [ "$put_rc" -eq 0 ] || fail "upload of $1 failed (curl exit $put_rc, HTTP ${put_code:-000})"
  case "$put_code" in
    2??) ;;
    *) fail "upload of $1 returned unexpected HTTP $put_code" ;;
  esac
}
read_status() {
  read_rc=0
  read_code=$(request --write-out '%{http_code}' --location "$@") || read_rc=$?
  [ "$read_rc" -eq 0 ] || fail "cannot read $* (curl exit $read_rc, HTTP ${read_code:-000})"
  case "$read_code" in
    200|404) printf '%s\n' "$read_code" ;;
    *) fail "cannot read $* (HTTP $read_code)" ;;
  esac
}
status() { read_status --head --output /dev/null "$1"; }

# Helm reads the archive. Parse its metadata and the chart's image defaults
# from its output using the same empty-tag fallback as the pod template.
archive_image() {
  helm show chart "$1" > "$out/chart.yaml" || fail "cannot read Chart.yaml from $1"
  metadata=$(yaml_json < "$out/chart.yaml") || fail "cannot parse Chart.yaml from $1"
  printf '%s\n' "$metadata" | jq -e --arg version "$version" '.name == "busbar" and .version == $version' >/dev/null \
    || fail "$1 is not a busbar $version chart archive"
  helm show values "$1" > "$out/values.yaml" || fail "cannot read values.yaml from $1"
  values=$(yaml_json < "$out/values.yaml") || fail "cannot parse values.yaml from $1"
  printf '%s\n' "$values" | jq -er --argjson chart "$metadata" '
    def nonempty: strings | select(length > 0);
    (.image.repository | nonempty) as $repository
    | (.image.digest | if type == "string" then sub("^@"; "") else "" end) as $digest
    | if ($digest | length) > 0 then
        "\($repository)@\($digest)"
      else
        (.image.tag | if . == null or . == "" then $chart.appVersion else . end | nonempty) as $tag
        | "\($repository):\($tag)"
      end
  ' || fail "cannot resolve the default image from $1"
}

# Hash extracted file contents and paths in a stable order. Tar ordering and
# metadata can differ when the same chart is packaged again.
archive_manifest() (
  mkdir "$2" || exit 1
  tar -xzf "$1" -C "$2" || exit 1
  cd "$2" || exit 1
  find . -type f -print > "$2.paths" || exit 1
  LC_ALL=C sort "$2.paths" > "$2.sorted" || exit 1
  while IFS= read -r path; do
    shasum -a 256 "$path" || exit 1
  done < "$2.sorted"
)

mkdir "$out/pkg" "$out/old"
code=$(read_status --output "$out/old/index.yaml" "$base/index.yaml") || exit 1
if [ "$code" = 200 ] && awk -v version="$version" '
  /^  busbar:[[:space:]]*$/ { chart=1; next }
  /^  [^ -]/ || /^[^[:space:]]/ { chart=0 }
  chart && $1 == "version:" { v=$2; gsub(/["\047]/, "", v); if (v == version) found=1 }
  END { exit !found }
' "$out/old/index.yaml"; then
  fail "refusing: chart $version is already published"
fi

if [ -n "$helm_sign_key" ]; then
  helm package "$root/charts/busbar" --destination "$out" \
    --sign --key "$helm_sign_key" --keyring "$helm_sign_keyring" >/dev/null
  [ -f "$out/busbar-$version.tgz.prov" ] || fail "helm package --sign did not produce busbar-$version.tgz.prov"
else
  helm package "$root/charts/busbar" --destination "$out" >/dev/null
fi
[ -f "$out/busbar-$version.tgz" ] || fail "helm package did not produce busbar-$version.tgz"

archive="busbar-$version.tgz"
image=$(archive_image "$out/$archive") || exit 1
case "$image" in
  *@sha256:*)
    "$verify_image" "${image%%@*}" "${image#*@}" || fail "default image verification failed for $image"
    ;;
  *)
    "$verify_image" "${image%:*}" "${image##*:}" || fail "default image verification failed for $image"
    ;;
esac

archive_status=$(status "$base/$archive") || exit 1
if [ "$archive_status" = 200 ]; then
  stored_status=$(read_status --output "$out/pkg/$archive" "$base/$archive") || exit 1
  [ "$stored_status" = 200 ] || fail "stored archive $archive disappeared during recovery"
  archive_manifest "$out/$archive" "$out/candidate" > "$out/candidate.manifest" \
    || fail "cannot read packaged chart $archive"
  archive_manifest "$out/pkg/$archive" "$out/stored" > "$out/stored.manifest" \
    || fail "cannot read stored archive $archive"
  cmp -s "$out/candidate.manifest" "$out/stored.manifest" \
    || fail "stored archive $archive contents differ from packaged chart"
else
  mv "$out/$archive" "$out/pkg/"
fi

case "$code" in
  200) ;;
  404)
    # Guard against truncating the live index if index.yaml was deleted or misrouted after R2-era charts shipped.
    prior_tags=$(git -C "$root" tag -l 'chart-v*') || fail "cannot list chart-v* tags"
    for prior_tag in $prior_tags; do
      prior_version=${prior_tag#chart-v}
      [ "$prior_version" = "$version" ] && continue
      printf '%s\n' "$prior_version" | grep -Eq '^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$' || continue
      r2_probe=$(status "$base/busbar-$prior_version.tgz") || exit 1
      [ "$r2_probe" = 404 ] \
        || fail "refusing backfill: $base/index.yaml returned 404 but R2-era archive busbar-$prior_version.tgz returned HTTP $r2_probe"
    done
    # First publish: backfill the GitHub-hosted charts (digest-checked) and carry their entries over.
    rm -f "$out/old/index.yaml"
    awk '
      /^  - / { d="" }
      /^    digest:/ { d=$2; gsub(/["\047]/, "", d) }
      /^    version:/ {
        v=$2; gsub(/["\047]/, "", v)
        print (d == "" ? "missing" : d), "https://github.com/GetBusbar/busbar-deploy-helm/releases/download/busbar-" v "/busbar-" v ".tgz"
      }
    ' "$root/docs/index.yaml" > "$out/backfill"
    [ -s "$out/backfill" ] || fail "no charts to backfill in docs/index.yaml"
    : > "$out/backfill_uploads"
    while read -r digest url; do
      name=${url##*/}
      historical_status=$(status "$base/$name") \
        || fail "backfill: cannot verify $name (expected digest $digest, actual digest unavailable)"
      if [ "$historical_status" = 200 ]; then
        stored_status=$(read_status --output "$out/old/$name" "$base/$name") && [ "$stored_status" = 200 ] \
          || fail "backfill: cannot verify $name (expected digest $digest, actual digest unavailable)"
      else
        request --fail --location -o "$out/old/$name" "$url" || fail "backfill: cannot fetch $url"
      fi
      actual=$(shasum -a 256 "$out/old/$name") \
        || fail "backfill: cannot verify $name (expected digest $digest, actual digest unavailable)"
      actual=${actual%% *}
      [ "$actual" = "$digest" ] || fail "backfill: $name digest mismatch (expected $digest, actual $actual)"
      [ "$historical_status" = 200 ] || printf '%s\n' "$name" >> "$out/backfill_uploads"
    done < "$out/backfill"
    while IFS= read -r name; do
      put "$name" "$out/old/$name"
    done < "$out/backfill_uploads"
    sed -E "s#https://(getbusbar\.com/helm|github\.com/GetBusbar/busbar-deploy-helm/releases/download/busbar-[^/]+)/#$base/#g" "$root/docs/index.yaml" > "$out/old/index.yaml"
    ;;
  *) fail "cannot read $base/index.yaml (HTTP $code)" ;;
esac

helm repo index "$out/pkg" --url "$base" --merge "$out/old/index.yaml"
# The chart (and optional provenance file) first, then the index that points at it.
if [ "$archive_status" = 404 ]; then
  put "$archive" "$out/pkg/$archive"
fi
if [ -f "$out/$archive.prov" ]; then
  prov_status=$(status "$base/$archive.prov") || exit 1
  if [ "$prov_status" = 404 ]; then
    put "$archive.prov" "$out/$archive.prov"
  fi
fi
put index.yaml "$out/pkg/index.yaml"
echo "published busbar chart $version to $base"
