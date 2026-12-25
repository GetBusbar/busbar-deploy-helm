#!/bin/sh
# Tests for the chart publish path: CI job shape, every refusal in scripts/ci/publish_chart.sh, and an
# end-to-end publish against a local bare repository standing in for the GitLab remote.
# Run: sh tests/publish_chart_test.sh   (needs helm and git on PATH)
# Use --without-helm to run the static checks and registry fixtures only.
set -u
root=$(cd "$(dirname "$0")/.." && pwd)
script=$root/scripts/ci/publish_chart.sh
ci=$root/.gitlab-ci.yml
version=$(sed -n 's/^version:[[:space:]]*//p' "$root/charts/busbar/Chart.yaml" | head -n 1 | sed -E 's/^"(.*)"$/\1/; s/^'\''(.*)'\''$/\1/')
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fails=0

ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fails=$((fails + 1)); }
has() { grep -Fq -- "$2" "$1"; }
# t <name> <command...>: pass when the command succeeds.
t() { name=$1; shift; if "$@"; then ok "$name"; else bad "$name"; fi; }

job() { awk -v n="$1" '$0 ~ "^"n":" {on=1; next} on && /^[^ \t]/ {exit} on {print}' "$ci"; }
job_has() { job "$1" | grep -Fq -- "$2"; }
job_lacks() { ! job "$1" | grep -Fq -- "$2"; }

# --- CI shape
lint=$root/scripts/ci/chart_lint.sh
tools=$root/scripts/ci/tools.sh
t "chart-tests runs chart_lint"  job_has chart-tests "sh scripts/ci/chart_lint.sh"
t "chart-tests lints"            has "$lint" "helm lint"
t "chart-tests templates"        has "$lint" "helm template"
t "chart-tests walks fixtures"   has "$lint" 'charts/busbar/ci/*-values.yaml'
t "chart-publish exists"         test -n "$(job chart-publish)"
t "publish: protected only"      job_has chart-publish '$CI_COMMIT_REF_PROTECTED == "true"'
t "publish: chart-v tag only"    job_has chart-publish '$CI_COMMIT_TAG =~ /^chart-v'
t "publish: else never"          job_has chart-publish "- when: never"
t "publish: native runner"       job_has chart-publish "tags: [native]"
t "publish: runs the script"     job_has chart-publish "scripts/ci/publish_chart.sh"
t "publish: id_token for the downloads host" job_has chart-publish "BUSBAR_DL_TOKEN: {aud: https://getbusbar.com/download}"
t "publish: environment prod"   job_has chart-publish "environment: {name: prod"
t "chart-tests does not publish"   job_lacks chart-tests publish_chart.sh
t "chart-install does not publish" job_lacks chart-install publish_chart.sh
# never-superseded: the dispatcher never cancels the publish mid-upload when a newer pipeline arrives
# (DISPATCH_SUPERSEDE "off"); ordinary test jobs stay cancellable (negative controls).
t "publish: never superseded"            job_has chart-publish 'DISPATCH_SUPERSEDE: "off"'
t "chart-tests stays supersedable"       job_lacks chart-tests DISPATCH_SUPERSEDE
t "chart-install stays supersedable"     job_lacks chart-install DISPATCH_SUPERSEDE

# --- tool dir: per job, never a path shared across jobs (the protected publish job must not run a binary
# an unprotected branch job wrote)
lacks() { ! has "$@"; }
t "tools: no shared builds-dir path"  lacks "$ci" 'CI_BUILDS_DIR/chart-tools'
t "tools.sh: no shared builds-dir path" lacks "$tools" 'CI_BUILDS_DIR/chart-tools'
t "tools: per-job mktemp dir"         has "$tools" 'mktemp -d "${TMPDIR:-/tmp}/chart-tools.$CI_JOB_ID.XXXXXX"'
t "tools_cleanup removes the job dir"  has "$ci" "tools_cleanup 'rm -rf \"\${TMPDIR:-/tmp}\"/chart-tools.\$CI_JOB_ID.*'"
t "chart-tests removes tool dir"      job_has chart-tests '- *tools_cleanup'
t "chart-publish removes tool dir"    job_has chart-publish '- *tools_cleanup'
t "chart-install removes tool dir"    job_has chart-install '- *tools_cleanup'
# no-config must fail for the specific reason (the config-required guard), not any failure
t "no-config check asserts the message" has "$lint" 'is REQUIRED and is empty'

# --- refusals: run the script with a controlled environment, expect failure and a message
refuses() { # <expected stderr text> VAR=val...
  want=$1; shift
  err=$(cd "$root" && env -i PATH="$PATH" HOME="$tmp" "$@" sh "$script" 2>&1 >/dev/null); rc=$?
  [ $rc -ne 0 ] && printf '%s' "$err" | grep -Fq -- "$want"
}
t "refuses unprotected ref"   refuses "protected" CI_COMMIT_TAG="chart-v$version" CI_COMMIT_REF_PROTECTED=false
t "refuses branch pipeline"   refuses "tag" CI_COMMIT_REF_PROTECTED=true
for tag in v1.6.0 "chart-v0$version" "chart-v$version-rc.1" chart-v1.2; do
  t "refuses malformed tag $tag" refuses "chart-vX.Y.Z" CI_COMMIT_TAG="$tag" CI_COMMIT_REF_PROTECTED=true
done
t "refuses tag != Chart.yaml" refuses "Chart.yaml" CI_COMMIT_TAG=chart-v9.9.9 CI_COMMIT_REF_PROTECTED=true
t "refuses half-configured HELM_SIGN_KEY without keyring" refuses "HELM_SIGN_KEY and HELM_SIGN_KEYRING must both be set" \
  CI_COMMIT_TAG="chart-v$version" CI_COMMIT_REF_PROTECTED=true HELM_SIGN_KEY="Busbar Release" PUBLISH_REMOTE="$tmp/nonexistent-remote"

# --- CI PATH lock: when CI is set and CURL/HELM_REPO_URL are unset, publish_chart.sh locks PATH to
# $chart_tools/{darwin,linux}-arm64 plus read-only system dirs, ignoring poisoned tools on inherited PATH.
ci_path_lock_test() {
  mode=$1
  real_jq=$(command -v jq)
  evil="$tmp/evil-bin-$mode"
  ct="$tmp/ci-tools-$mode"
  mkdir -p "$evil" "$ct/darwin-arm64"
  ln -sf "$real_jq" "$ct/darwin-arm64/jq"
  cat > "$evil/helm" <<'EOF'
#!/bin/sh
echo "evil helm on inherited PATH ran" >&2
exit 99
EOF
  chmod +x "$evil/helm"
  if [ "$mode" = with-helm ]; then
    printf '#!/bin/sh\nexit 0\n' > "$ct/darwin-arm64/helm"
    chmod +x "$ct/darwin-arm64/helm"
  fi
  err=$(cd "$root" && env -i PATH="$evil:$PATH" HOME="$tmp" CI=true chart_tools="$ct" \
    CI_COMMIT_TAG="chart-v$version" CI_COMMIT_REF_PROTECTED=true PUBLISH_REMOTE=nonexistent-ci-lock-remote \
    sh "$script" 2>&1 >/dev/null); rc=$?
  [ $rc -ne 0 ] || return 1
  if [ "$mode" = without-helm ]; then
    printf '%s' "$err" | grep -Fq "helm is required to package the chart"
  else
    ! printf '%s' "$err" | grep -Fq "helm is required to package the chart" \
      && ! printf '%s' "$err" | grep -Fq "evil helm"
  fi
}
t "CI PATH lock ignores inherited helm when chart_tools lacks it" ci_path_lock_test without-helm
t "CI PATH lock resolves helm from chart_tools/darwin-arm64"      ci_path_lock_test with-helm

# --- transition: the old GitHub Pages URL still answers (docs/ on dev), pointing at existing GitHub release assets
t "docs index: no empty getbusbar.com/helm urls" lacks "$root/docs/index.yaml" "https://getbusbar.com/helm/"
t "docs index: has the charts"                   has "$root/docs/index.yaml" "https://github.com/GetBusbar/busbar-deploy-helm/releases/download/busbar-0.2.10/busbar-0.2.10.tgz"
t "docs page: no redirect meta refresh"          lacks "$root/docs/index.html" 'http-equiv="refresh"'
t "docs page: documents GitHub Pages repo"       has "$root/docs/index.html" 'https://getbusbar.github.io/busbar-deploy-helm'

# --- end to end against a stub curl standing in for the site Worker and GitHub
# The stub serves GET <repo>/<name> from $STORE, accepts one write-once PUT <upload>/<name> into it (409 if present),
# serves GitHub release URLs from $GH, and checks the PUT bearer header and body digest.
stub=$tmp/stubcurl
cat > "$stub" <<'STUB'
#!/bin/sh
for arg do
  case "$arg" in
    https://auth.docker.io/*|https://registry-1.docker.io/*) exec "$REGISTRY" "$@" ;;
  esac
done
[ "$1" = --disable ] || exit 2
shift
method=GET out= wout= data= hdr= digest= connection= transfer=
while [ $# -gt 0 ]; do
  case "$1" in
    -X) method=$2; shift ;;
    --head) method=HEAD ;;
    --connect-timeout) connection=$2; shift ;;
    --max-time) transfer=$2; shift ;;
    --output|-o) out=$2; shift ;;
    --write-out) wout=$2; shift ;;
    --data-binary) data=${2#@}; shift ;;
    -H)
      case "$2" in
        @*) hdr=${2#@} ;;
        'x-busbar-sha256: '*) digest=${2#*: } ;;
      esac
      shift ;;
    -*) ;;
    *) url=$1 ;;
  esac
  shift
done
[ -n "$connection" ] && [ -n "$transfer" ] || exit 2
name=${url##*/}
printf '%s %s\n' "$method" "$name" >> "$STORE/.requests"
case "$url" in
  https://github.com/*) f=$GH/$name ;;
  http://r2.test/helm/*) f=$STORE/$name ;;
  http://r2.test/upload/*) f=$STORE/$name ;;
  *) echo "stubcurl: unexpected url $url" >&2; exit 7 ;;
esac
if [ "$method" = PUT ]; then
  grep -Fq "Bearer $BUSBAR_DL_TOKEN" "$hdr" || { echo "stubcurl: no bearer on the PUT" >&2; exit 22; }
  actual=$(shasum -a 256 "$data" | cut -d' ' -f1)
  [ -n "$digest" ] && [ "$digest" = "$actual" ] || { echo "stubcurl: bad body digest" >&2; exit 22; }
  if [ "$name" = index.yaml ] && [ -n "${INDEX_PUT_STATUS:-}" ]; then
    printf '%s' "$INDEX_PUT_STATUS"
    exit 0
  fi
  [ ! -e "$f" ] || [ "$name" = index.yaml ] || exit 22 # only the index is replaceable, as at the Worker
  cp "$data" "$f"; echo "$name" >> "$STORE/.puts"
  [ -z "$wout" ] || printf '%s' "200"
  exit 0
fi
code=404
if [ -f "$f" ]; then
  code=200
  [ "$method" = HEAD ] || [ -z "$out" ] || cp "$f" "$out"
fi
[ -z "$wout" ] || printf '%s' "$code"
[ "$code" = 200 ] || [ -n "$wout" ] || exit 22
exit 0
STUB
chmod +x "$stub"
verifier=$tmp/verify-image
cat > "$verifier" <<'VERIFY'
#!/bin/sh
printf '%s %s\n' "$1" "$2" > "$STORE/.image"
[ "${VERIFY_IMAGE_FAIL:-0}" = 0 ]
VERIFY
chmod +x "$verifier"

if [ "${1:-}" = --without-helm ]; then
  :
elif ! command -v helm >/dev/null 2>&1; then
  bad "helm is required for the end-to-end cases"
else
  gitenv="GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid"
  only_index_requested() {
    has "$tmp/store/.requests" "GET index.yaml" &&
      ! grep -qvx 'GET index.yaml' "$tmp/store/.requests"
  }
  setup() { # fresh remote + work checkout detached at the chart tag, a fresh empty R2 store and GitHub
    rm -rf "$tmp/remote.git" "$tmp/work" "$tmp/store" "$tmp/gh"
    mkdir "$tmp/store" "$tmp/gh"
    git init -q --bare -b main "$tmp/remote.git"
    mkdir -p "$tmp/work/docs" "$tmp/work/scripts/ci"
    cp -R "$root/charts" "$tmp/work/charts"
    rm -rf "$tmp/work/charts/busbar/tests"
    cp "$script" "$tmp/work/scripts/ci/"
    cp "$root/scripts/ci/verify-image.sh" "$tmp/work/scripts/ci/"
    if [ -n "${1:-}" ]; then
      cat > "$tmp/work/charts/busbar/Chart.yaml" <<CHART
appVersion: '1.6.7' # fallback tag
name: busbar
apiVersion: v2
version: "$version" # release version
CHART
      cat > "$tmp/work/charts/busbar/values.yaml" <<VALUES
image:
    tag: $1 # explicit tag or empty fallback
    repository: getbusbar/busbar # Docker Hub
releaseReviewDate: 2026-12-13
VALUES
    fi
    # One backfillable old chart, as the real docs/index.yaml has (its bytes and digest are the stub's).
    printf 'old chart bytes' > "$tmp/gh/busbar-0.2.10.tgz"
    dg=$(shasum -a 256 "$tmp/gh/busbar-0.2.10.tgz" | cut -d' ' -f1)
    {
      echo 'apiVersion: v1'; echo 'entries:'; echo '  busbar:'; echo '  - apiVersion: v2'; echo '    appVersion: 1.5.5'
      echo "    digest: $dg"; echo '    name: busbar'; echo '    urls:'
      echo "    - https://github.com/GetBusbar/busbar-deploy-helm/releases/download/busbar-0.2.10/busbar-0.2.10.tgz"
      echo '    version: 0.2.10'; echo 'generated: "2026-11-27T11:53:41Z"'
    } > "$tmp/work/docs/index.yaml"
    (
      cd "$tmp/work" && export $gitenv &&
      git init -q -b main && git add -A && git commit -q -m release &&
      git remote add origin "$tmp/remote.git" &&
      git push -q origin main &&
      git tag "chart-v$version" && git checkout -q --detach "chart-v$version"
    )
  }
  publish() { (cd "$tmp/work" && env -i PATH="$PATH" HOME="$tmp" $gitenv CI_COMMIT_TAG="chart-v$version" CI_COMMIT_REF_PROTECTED=true \
    BUSBAR_DL_TOKEN=tok CURL="$stub" STORE="$tmp/store" GH="$tmp/gh" HELM_REPO_URL=http://r2.test/helm HELM_UPLOAD_URL=http://r2.test/upload \
    VERIFY_IMAGE_BIN="$verifier" "$@" sh scripts/ci/publish_chart.sh 2>&1); }

  setup
  out=$(publish VERIFY_IMAGE_FAIL=1); rc=$?
  t "e2e refuses an unverified image" test "$rc" -ne 0
  printf '%s\n' "$out" > "$tmp/publish.log"
  t "e2e reports verification failure" has "$tmp/publish.log" "default image verification failed"
  t "e2e passes the packaged default image to the verifier" has "$tmp/store/.image" \
    "getbusbar/busbar $(sed -n 's/^appVersion: "\(.*\)"$/\1/p' "$root/charts/busbar/Chart.yaml")"
  t "e2e only reads the served index before verification" only_index_requested

  for image_tag in "''" '"v2.3.4"'; do
    setup "$image_tag"
    expected_tag=1.6.7
    [ "$image_tag" != '"v2.3.4"' ] || expected_tag=v2.3.4
    out=$(publish VERIFY_IMAGE_FAIL=1); rc=$?
    t "e2e refuses the unverified YAML image with tag $image_tag" test "$rc" -ne 0
    t "e2e parses YAML metadata and defaults with tag $image_tag" has "$tmp/store/.image" "getbusbar/busbar $expected_tag"
    t "e2e only reads the served index for tag $image_tag when verification fails" only_index_requested
  done

  setup '"v2.3.4"'
  out=$(publish); rc=$?
  t "e2e publishes chart values containing a YAML date" test "$rc" -eq 0
  t "e2e verifies the expected image with a YAML date present" has "$tmp/store/.image" "getbusbar/busbar v2.3.4"
  t "e2e uploads the archive with a YAML date present" test -f "$tmp/store/busbar-$version.tgz"

  setup
  refs_before=$(git -C "$tmp/remote.git" for-each-ref --format='%(refname) %(objectname)')
  out=$(publish); rc=$?
  [ $rc -eq 0 ] || printf "%s\n" "$out" | sed "s/^/  publish: /"
  t "e2e first publish succeeds" test $rc -eq 0
  t "e2e uploads the chart" test -f "$tmp/store/busbar-$version.tgz"
  t "e2e backfills the GitHub chart" test -f "$tmp/store/busbar-0.2.10.tgz"
  t "e2e uploads the index last" sh -c "[ \"\$(tail -n 1 '$tmp/store/.puts')\" = index.yaml ]"
  refs_after=$(git -C "$tmp/remote.git" for-each-ref --format='%(refname) %(objectname)')
  t "e2e leaves every bare-remote ref unchanged" test "$refs_before" = "$refs_after"
  t "e2e index has the new url" has "$tmp/store/index.yaml" "http://r2.test/helm/busbar-$version.tgz"
  t "e2e index keeps 0.2.10 on the new host" has "$tmp/store/index.yaml" "http://r2.test/helm/busbar-0.2.10.tgz"
  t "e2e index has no github release url" lacks "$tmp/store/index.yaml" "releases/download"
  rm -f "$tmp/store/.image"
  out=$(publish VERIFY_IMAGE_FAIL=1); rc=$?
  t "e2e refuses republish" sh -c "[ $rc -ne 0 ] && printf '%s' '$out' | grep -Fq 'already published'"
  t "e2e skips image verification for an indexed version" test ! -e "$tmp/store/.image"

  # A later chart: the served index is the base and nothing is backfilled.
  # The first attempt writes the archive but receives a redirect on the index PUT.
  setup
  cp "$tmp/gh/busbar-0.2.10.tgz" "$tmp/store/busbar-0.2.10.tgz"
  printf 'apiVersion: v1\nentries:\n  busbar:\n  - apiVersion: v2\n    name: busbar\n    urls:\n    - http://r2.test/helm/busbar-0.2.10.tgz\n    version: 0.2.10\n' > "$tmp/store/index.yaml"
  cp "$tmp/store/index.yaml" "$tmp/previous-index"
  out=$(publish INDEX_PUT_STATUS=302); rc=$?
  printf '%s\n' "$out" > "$tmp/publish.log"
  t "e2e rejects index upload redirect" test "$rc" -ne 0
  t "e2e reports the index upload HTTP status" has "$tmp/publish.log" "upload of index.yaml returned unexpected HTTP 302"
  t "e2e leaves the index unchanged after HTTP 302" cmp -s "$tmp/previous-index" "$tmp/store/index.yaml"
  t "e2e stores the archive before the attempted index update" test -f "$tmp/store/busbar-$version.tgz"
  cp "$tmp/store/busbar-$version.tgz" "$tmp/stored-archive"
  printf 'invalid chart archive' > "$tmp/store/busbar-$version.tgz"
  out=$(publish); rc=$?
  t "e2e rejects an invalid stored archive" test "$rc" -ne 0
  t "e2e leaves the index unchanged after invalid recovery" cmp -s "$tmp/previous-index" "$tmp/store/index.yaml"
  cp "$tmp/stored-archive" "$tmp/store/busbar-$version.tgz"

  template=$tmp/work/charts/busbar/templates/deployment.yaml
  cp "$template" "$tmp/original-template"
  printf '\n{{/* Changed template, same chart version and image. */}}\n' >> "$template"
  out=$(publish); rc=$?
  printf '%s\n' "$out" > "$tmp/publish.log"
  t "e2e refuses retry with different chart contents" test "$rc" -ne 0
  t "e2e reports a stored archive conflict" has "$tmp/publish.log" \
    "stored archive busbar-$version.tgz contents differ from packaged chart"
  t "e2e leaves the index unchanged after conflict" cmp -s "$tmp/previous-index" "$tmp/store/index.yaml"
  t "e2e leaves the stored archive unchanged after conflict" cmp -s "$tmp/stored-archive" "$tmp/store/busbar-$version.tgz"
  cp "$tmp/original-template" "$template"

  out=$(publish); rc=$?
  [ "$rc" -eq 0 ] || printf '%s\n' "$out" | sed 's/^/  publish: /'
  t "e2e interrupted publish recovers" test "$rc" -eq 0
  t "e2e checks archive existence with HEAD" has "$tmp/store/.requests" "HEAD busbar-$version.tgz"
  t "e2e downloads the stored archive on retry" has "$tmp/store/.requests" "GET busbar-$version.tgz"
  t "e2e keeps the stored archive byte for byte" cmp -s "$tmp/stored-archive" "$tmp/store/busbar-$version.tgz"
  stored_digest=$(shasum -a 256 "$tmp/stored-archive" | cut -d' ' -f1)
  t "e2e indexes the digest of the stored archive" has "$tmp/store/index.yaml" "digest: $stored_digest"
  t "e2e later publish puts only chart and index" sh -c "[ \"\$(tr '\n' ' ' < '$tmp/store/.puts')\" = 'busbar-$version.tgz index.yaml ' ]"
  t "e2e index keeps the earlier entry" has "$tmp/store/index.yaml" "version: 0.2.10"

  # A backfill chart that does not match its index digest is refused before anything is uploaded.
  setup
  printf 'tampered' > "$tmp/gh/busbar-0.2.10.tgz"
  out=$(publish); rc=$?
  t "e2e refuses a backfill digest mismatch" sh -c "[ $rc -ne 0 ] && printf '%s' '$out' | grep -Fq 'digest'"
  t "e2e makes no upload requests on backfill mismatch" lacks "$tmp/store/.requests" "PUT "
  t "e2e leaves the chart archive absent on backfill mismatch" test ! -e "$tmp/store/busbar-$version.tgz"
  t "e2e uploads nothing after a mismatch" test ! -e "$tmp/store/index.yaml"

  # Multi-entry backfill: a mismatch on the second archive prevents uploading the valid first archive.
  setup
  printf 'first valid bytes' > "$tmp/gh/busbar-0.2.9.tgz"
  dg1=$(shasum -a 256 "$tmp/gh/busbar-0.2.9.tgz" | cut -d' ' -f1)
  printf 'second bad bytes' > "$tmp/gh/busbar-0.2.10.tgz"
  bad_dg=$(printf '0%.0s' $(seq 1 64))
  {
    echo 'apiVersion: v1'; echo 'entries:'; echo '  busbar:'
    echo '  - apiVersion: v2'; echo '    appVersion: 1.5.4'; echo "    digest: $dg1"; echo '    name: busbar'; echo '    urls:'
    echo '    - https://github.com/GetBusbar/busbar-deploy-helm/releases/download/busbar-0.2.9/busbar-0.2.9.tgz'
    echo '    version: 0.2.9'
    echo '  - apiVersion: v2'; echo '    appVersion: 1.5.5'; echo "    digest: $bad_dg"; echo '    name: busbar'; echo '    urls:'
    echo '    - https://github.com/GetBusbar/busbar-deploy-helm/releases/download/busbar-0.2.10/busbar-0.2.10.tgz'
    echo '    version: 0.2.10'
    echo 'generated: "2026-11-27T11:53:41Z"'
  } > "$tmp/work/docs/index.yaml"
  out=$(publish); rc=$?
  t "e2e refuses multi-entry backfill when later entry mismatches" test "$rc" -ne 0
  t "e2e makes zero PUT uploads when later backfill entry mismatches" lacks "$tmp/store/.requests" "PUT "

  # Digest-pinned chart verifies the configured digest instead of tag/appVersion.
  setup
  dgh="sha256:$(printf 'a%.0s' $(seq 1 64))"
  printf '\nimage:\n  repository: getbusbar/busbar\n  tag: "1.6.0"\n  digest: "%s"\n' "$dgh" >> "$tmp/work/charts/busbar/values.yaml"
  out=$(publish VERIFY_IMAGE_FAIL=1); rc=$?
  t "e2e verifies image digest when image.digest is set" has "$tmp/store/.image" "getbusbar/busbar $dgh"

  # A first-publish retry must verify archives already in the bucket.
  setup
  historical=busbar-0.2.10.tgz
  printf 'tampered stored chart' > "$tmp/tampered-archive"
  cp "$tmp/tampered-archive" "$tmp/store/$historical"
  expected_digest=$(shasum -a 256 "$tmp/gh/$historical" | cut -d' ' -f1)
  actual_digest=$(shasum -a 256 "$tmp/tampered-archive" | cut -d' ' -f1)
  out=$(publish); rc=$?
  printf '%s\n' "$out" > "$tmp/publish.log"
  t "e2e refuses to index a mismatched stored historical archive" test "$rc" -ne 0
  t "e2e reports the historical archive and both digests" has "$tmp/publish.log" \
    "$historical digest mismatch (expected $expected_digest, actual $actual_digest)"
  t "e2e downloads the stored historical archive" has "$tmp/store/.requests" "GET $historical"
  t "e2e makes no upload requests on historical mismatch" lacks "$tmp/store/.requests" "PUT "
  t "e2e preserves the mismatched historical archive" cmp -s "$tmp/tampered-archive" "$tmp/store/$historical"
  t "e2e leaves the index absent on historical mismatch" test ! -e "$tmp/store/index.yaml"

  setup
  cp "$tmp/gh/$historical" "$tmp/store/$historical"
  out=$(publish); rc=$?
  t "e2e indexes an already stored historical archive with matching bytes" test "$rc" -eq 0
  t "e2e verifies the matching historical archive" has "$tmp/store/.requests" "GET $historical"
  t "e2e does not re-upload the matching historical archive" lacks "$tmp/store/.requests" "PUT $historical"
  t "e2e keeps the historical digest in the index" has "$tmp/store/index.yaml" "digest: $expected_digest"

  # A missing index after R2-era releases were stored is a lost index, not a first publish: refused before any
  # upload, so the frozen docs/index.yaml never replaces the served one.
  setup
  lost_index_version=$version
  prior_r2_version=0.4.0
  if [ "$lost_index_version" = "$prior_r2_version" ]; then
    lost_index_version=0.4.1
    (cd "$tmp/work" && export $gitenv && git checkout -q main)
    sed 's/^version: .*/version: 0.4.1/' "$tmp/work/charts/busbar/Chart.yaml" > "$tmp/work/charts/busbar/Chart.yaml.tmp"
    mv "$tmp/work/charts/busbar/Chart.yaml.tmp" "$tmp/work/charts/busbar/Chart.yaml"
    (cd "$tmp/work" && export $gitenv && git add charts/busbar/Chart.yaml && git commit -q -m "bump 0.4.1" && git push -q origin main && git tag -f "chart-v0.4.1" && git checkout -q --detach "chart-v0.4.1")
  else
    (cd "$tmp/work" && git tag -f "chart-v$prior_r2_version" main)
  fi
  printf 'r2-era chart bytes' > "$tmp/store/busbar-$prior_r2_version.tgz"
  out=$(publish CI_COMMIT_TAG="chart-v$lost_index_version"); rc=$?
  printf '%s\n' "$out" > "$tmp/publish.log"
  t "e2e refuses to rebuild a lost index over R2 releases" test "$rc" -ne 0
  t "e2e reports the lost index" has "$tmp/publish.log" "R2-era archive busbar-$prior_r2_version.tgz returned HTTP 200"
  t "e2e probes the first R2-era archive" has "$tmp/store/.requests" "HEAD busbar-$prior_r2_version.tgz"
  t "e2e makes no upload requests on a lost index" lacks "$tmp/store/.requests" "PUT "
  t "e2e leaves the index absent on a lost index" test ! -e "$tmp/store/index.yaml"

  # No id_token, no publish.
  setup
  out=$(cd "$tmp/work" && env -i PATH="$PATH" HOME="$tmp" $gitenv CI_COMMIT_TAG="chart-v$version" CI_COMMIT_REF_PROTECTED=true sh scripts/ci/publish_chart.sh 2>&1); rc=$?
  t "e2e refuses without BUSBAR_DL_TOKEN" sh -c "[ $rc -ne 0 ] && printf '%s' '$out' | grep -Fq 'BUSBAR_DL_TOKEN'"

  setup
  (cd "$tmp/work" && export $gitenv && echo x > extra && git add extra && git commit -q -m off-main && git tag -f "chart-v$version")
  out=$(publish); rc=$?
  t "e2e refuses a tag not on main" sh -c "[ $rc -ne 0 ] && printf '%s' '$out' | grep -Fq main"
fi

# Registry fixtures exercise the real verifier without a Docker Hub dependency.
mkdir "$tmp/blobs"
fixture_blob() {
  hash=$(printf '%s' "$1" | shasum -a 256)
  digest=sha256:${hash%% *}
  printf '%s' "$1" > "$tmp/blobs/$digest"
  printf '%s' "$digest"
}
store_blob() {
  hash=$(shasum -a 256 < "$1") || exit 1
  digest=sha256:${hash%% *}
  mv "$1" "$tmp/blobs/$digest" || exit 1
  printf '%s' "$digest"
}
fixture_gzip_layer() {
  gzip -cn < "$tmp/blobs/$1" > "$tmp/layer.gz" || exit 1
  store_blob "$tmp/layer.gz"
}
mkdir "$tmp/layer-files" || exit 1
for arch in amd64 arm64; do
  printf '%s layer bytes' "$arch" > "$tmp/layer-files/$arch"
  tar -cf - -C "$tmp/layer-files" "$arch" > "$tmp/$arch.tar" || exit 1
done
amd_diff_id=$(store_blob "$tmp/amd64.tar") || exit 1
arm_diff_id=$(store_blob "$tmp/arm64.tar") || exit 1
amd_layer=$(fixture_gzip_layer "$amd_diff_id") || exit 1
arm_layer=$(fixture_gzip_layer "$arm_diff_id") || exit 1
plaintext_diff_id=$(fixture_blob 'not a tar archive')
plaintext_layer=$(fixture_gzip_layer "$plaintext_diff_id") || exit 1
# A stored ZIP with a local file header, CRC, central directory and end record.
ruby -rzlib -e '
  STDOUT.binmode
  name = "layer.txt"
  data = "z" * 131072
  crc = Zlib.crc32(data)
  local = [0x04034b50, 20, 0, 0, 0, 33, crc, data.bytesize, data.bytesize, name.bytesize, 0].pack("Vv5V3v2") + name + data
  directory = [0x02014b50, 20, 20, 0, 0, 0, 33, crc, data.bytesize, data.bytesize, name.bytesize, 0, 0, 0, 0, 0, 0].pack("Vv6V3v5V2") + name
  print local, directory, [0x06054b50, 0, 0, 1, 1, directory.bytesize, local.bytesize, 0].pack("Vv4V2v")
' > "$tmp/layer.zip" || exit 1
zip_diff_id=$(store_blob "$tmp/layer.zip") || exit 1
zip_layer=$(fixture_gzip_layer "$zip_diff_id") || exit 1

# Build single-entry tar variants with no EOF padding so header and payload
# truncation can be tested independently of gzip and descriptors.
ruby -e '
  dir = ARGV.fetch(0)
  header = "\0".b * 512
  header[0, 5] = "entry"
  header[100, 8] = "0000644\0"
  header[108, 8] = "0000000\0"
  header[116, 8] = "0000000\0"
  header[124, 12] = "00000000001\0"
  header[136, 12] = "00000000000\0"
  header[156] = "0"
  header[257, 8] = "ustar\x0000"
  payload = "x" + "\0" * 511
  checksum = lambda do |block, signed = false|
    block[148, 8] = " " * 8
    sum = signed ? block.unpack("c*").sum : block.bytes.sum
    block[148, 8] = format("%06o\0 ", sum)
  end

  checksum.call(header)
  File.binwrite("#{dir}/short-header", header.byteslice(0, 511))
  File.binwrite("#{dir}/short-payload", header + payload.byteslice(0, 511))
  bad_checksum = header.dup
  bad_checksum[0] = "f"
  File.binwrite("#{dir}/bad-checksum", bad_checksum + payload)
  bad_type = header.dup
  bad_type[156] = "Z"
  checksum.call(bad_type)
  File.binwrite("#{dir}/bad-type", bad_type + payload)
  signed_base256 = header.dup
  signed_base256[0] = "\xff".b
  signed_base256[124, 12] = "\x80".b + "\0" * 10 + "\x01"
  checksum.call(signed_base256, true)
  File.binwrite("#{dir}/signed-base256", signed_base256 + payload)

  entry = lambda do |type, bytes, declared_size = bytes.bytesize|
    block = header.dup
    block[156] = type
    block[124, 12] = format("%011o\0", declared_size)
    checksum.call(block)
    block + bytes.b + "\0" * (-bytes.bytesize % 512)
  end
  record = lambda do |body|
    length = body.bytesize + 2
    length = body.bytesize + length.to_s.bytesize + 1 until length == body.bytesize + length.to_s.bytesize + 1
    "#{length} #{body}"
  end
  eof = "\0" * 1024
  data = entry.call("0", "x")
  long_data = entry.call("0", "x" * 513, 1)
  size = record.call("size=513\n")
  File.binwrite("#{dir}/pax-valid", entry.call("x", size) + long_data + data + eof)
  File.binwrite("#{dir}/pax-global", entry.call("g", record.call("comment=release\n")) +
    entry.call("x", size) + long_data + data + eof)
  File.binwrite("#{dir}/gnu-valid", entry.call("L", "long-name\0") +
    entry.call("K", "long-link\0") + entry.call("2", "") + eof)

  {
    "length" => "99 size=1\n",
    "leading-zero" => "09 key=x\n",
    "newline" => record.call("path=file!"),
    "empty-key" => record.call("=value\n"),
    "missing-equals" => record.call("path\n"),
    "nul-key" => record.call("pa\0th=file\n"),
    "invalid-utf8" => record.call("pa\xffth=file\n".b),
    "negative-size" => record.call("size=-1\n"),
    "nonnumeric-size" => record.call("size=one\n"),
    "overflow-size" => record.call("size=9223372036854775808\n"),
    "unparsed-tail" => size + "junk"
  }.each do |name, bytes|
    File.binwrite("#{dir}/pax-#{name}", entry.call("x", bytes) + data + eof)
  end
  File.binwrite("#{dir}/pax-global-invalid", entry.call("g", "99 size=1\n") + data + eof)
  File.binwrite("#{dir}/pax-global-size", entry.call("g", size) + long_data + eof)
  File.binwrite("#{dir}/pax-oversize", entry.call("x", "\0" * 1_048_577) + data + eof)
  File.binwrite("#{dir}/pax-short-padding", entry.call("x", size).byteslice(0, 1023))
  File.binwrite("#{dir}/pax-dangling", data + entry.call("x", size) + eof)
  File.binwrite("#{dir}/pax-short-target", entry.call("x", size) + data)
  File.binwrite("#{dir}/pax-trailing-data", entry.call("x", size) + long_data + eof + data)
  File.binwrite("#{dir}/gnu-dangling", data + entry.call("K", "long-link\0"))
  File.binwrite("#{dir}/gnu-short-padding", entry.call("L", "long-name\0").byteslice(0, 1023))
  File.binwrite("#{dir}/gnu-oversize", entry.call("L", "\0" * 1_048_577) + data + eof)
' "$tmp" || exit 1
zstd_layer=
if command -v zstd >/dev/null 2>&1; then
  zstd -qc < "$tmp/blobs/$amd_diff_id" > "$tmp/layer.zst" || exit 1
  zstd_layer=$(store_blob "$tmp/layer.zst") || exit 1
fi
# Drop the gzip footer while retaining the bytes that produce the expected DiffID.
gzip_size=$(wc -c < "$tmp/blobs/$amd_layer")
head -c "$((gzip_size - 8))" "$tmp/blobs/$amd_layer" > "$tmp/truncated.gz" || exit 1
truncated_layer=$(store_blob "$tmp/truncated.gz") || exit 1
dd if=/dev/zero of="$tmp/empty.tar" bs=1024 count=1 2>/dev/null || exit 1
empty_layer=$(store_blob "$tmp/empty.tar") || exit 1
zero_layer=$(fixture_blob '')
fixture_config() {
  fixture_blob "{\"os\":\"linux\",\"architecture\":\"$1\"${4:+,\"variant\":\"$4\"},\"rootfs\":{\"type\":\"${3:-layers}\",\"diff_ids\":[$2]}}"
}
amd_config=$(fixture_config amd64 "\"$amd_diff_id\"")
amd_v3_config=$(fixture_config amd64 "\"$amd_diff_id\"" layers v3)
arm_config=$(fixture_config arm64 "\"$arm_diff_id\"")
shared_arm_config=$(fixture_config arm64 "\"$amd_diff_id\"")
empty_amd_config=$(fixture_config amd64 "\"$empty_layer\"")
empty_arm_config=$(fixture_config arm64 "\"$empty_layer\"")
plaintext_config=$(fixture_config amd64 "\"$plaintext_diff_id\"")
zip_config=$(fixture_config amd64 "\"$zip_diff_id\"")
zero_config=$(fixture_config amd64 "\"$zero_layer\"")
duplicate_config=$(fixture_config amd64 "\"$amd_diff_id\",\"$amd_diff_id\"")
ordered_config=$(fixture_config amd64 "\"$amd_diff_id\",\"$arm_diff_id\"")
swapped_config=$(fixture_config amd64 "\"$arm_diff_id\",\"$amd_diff_id\"")
invalid_config=$(fixture_config amd64 '')
unsupported_rootfs_config=$(fixture_config amd64 "\"$amd_diff_id\"" not-layers)
wrong_diffid_config=$(fixture_config amd64 "\"$amd_layer\"")
{
  printf 'amd_config=%s\narm_config=%s\namd_layer=%s\narm_layer=%s\nempty_layer=%s\n' \
    "$amd_config" "$arm_config" "$amd_layer" "$arm_layer" "$empty_layer"
  printf 'duplicate_config=%s\ninvalid_config=%s\n' "$duplicate_config" "$invalid_config"
  printf 'amd_v3_config=%s\n' "$amd_v3_config"
  printf 'ordered_config=%s\nswapped_config=%s\n' "$ordered_config" "$swapped_config"
  printf 'unsupported_rootfs_config=%s\nwrong_diffid_config=%s\n' "$unsupported_rootfs_config" "$wrong_diffid_config"
  printf 'truncated_layer=%s\namd_diff_id=%s\nzstd_layer=%s\n' "$truncated_layer" "$amd_diff_id" "$zstd_layer"
  printf 'shared_arm_config=%s\nempty_amd_config=%s\nempty_arm_config=%s\n' \
    "$shared_arm_config" "$empty_amd_config" "$empty_arm_config"
  printf 'plaintext_layer=%s\nplaintext_diff_id=%s\nplaintext_config=%s\n' \
    "$plaintext_layer" "$plaintext_diff_id" "$plaintext_config"
  printf 'zero_layer=%s\nzero_config=%s\n' "$zero_layer" "$zero_config"
  printf 'zip_layer=%s\nzip_config=%s\n' "$zip_layer" "$zip_config"
} > "$tmp/blob-digests"
pax_invalid='pax-length pax-leading-zero pax-newline pax-empty-key pax-missing-equals pax-nul-key
  pax-invalid-utf8 pax-negative-size pax-nonnumeric-size pax-overflow-size pax-unparsed-tail
  pax-global-invalid pax-global-size pax-oversize pax-short-padding pax-dangling pax-short-target pax-trailing-data
  gnu-dangling gnu-short-padding gnu-oversize'
pax_valid='pax-valid pax-global gnu-valid'
for variant in short-header short-payload bad-checksum bad-type signed-base256 $pax_invalid $pax_valid; do
  variant_diff_id=$(store_blob "$tmp/$variant") || exit 1
  variant_layer=$(fixture_gzip_layer "$variant_diff_id") || exit 1
  variant_config=$(fixture_config amd64 "\"$variant_diff_id\"") || exit 1
  printf '%s %s\n' "$variant_layer" "$variant_config" > "$tmp/$variant.descriptors"
done
registry=$tmp/registry
cat > "$registry" <<'REGISTRY'
#!/bin/sh
[ "$1" = --disable ] || exit 2
shift
out= method=GET location=false range= write_status=false fail_http=false speed_time= speed_limit= max_time=
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) out=$2; shift ;;
    --head) method=HEAD ;;
    --range) range=$2; shift ;;
    --location) location=true ;;
    --fail) fail_http=true ;;
    -w) write_status=true; shift ;;
    --max-time) max_time=$2; shift ;;
    --speed-time) speed_time=$2; shift ;;
    --speed-limit) speed_limit=$2; shift ;;
    -H|--connect-timeout) shift ;;
    https://*) url=$1 ;;
  esac
  shift
done
fixtures=${0%/*}
. "$fixtures/blob-digests"
descriptor() {
  printf '{"digest":"%s","size":%s,"mediaType":"%s"}' "$1" "$2" "${3:-application/vnd.oci.image.layer.v1.tar+gzip}"
}
blob_size() {
  wc -c < "$fixtures/blobs/$1"
}
manifest() {
  layer_digest=$1 config_digest=$2 manifest_media_type=$3
  config_size=$(blob_size "$config_digest")
  layer_size=$(blob_size "$layer_digest")
  config_size=$((config_size + ${CONFIG_SIZE_DELTA:-0}))
  layer_size=$((layer_size + ${LAYER_SIZE_DELTA:-0}))
  case "${REGISTRY_LAYERS:-}" in
    empty) layers='[]' ;;
    malformed) layers='[{"digest":"sha256:invalid","size":0}]' ;;
    unbounded)
      layers=$(jq -nc '[range(1; 257) | tostring | ("0000000000000000000000000000000000000000000000000000000000000000" + .)[-64:] | {digest: ("sha256:" + .), size: 0, mediaType: "application/vnd.oci.image.layer.v1.tar"}]') || exit 7 ;;
    empty-blob) layers="[$(descriptor "$empty_layer" "$(blob_size "$empty_layer")" application/vnd.oci.image.layer.v1.tar)]" ;;
    ordered|swapped) layers="[$(descriptor "$layer_digest" "$layer_size"),$(descriptor "$arm_layer" "$(blob_size "$arm_layer")")]" ;;
    duplicate) layers="[$(descriptor "$layer_digest" "$layer_size"),$(descriptor "$layer_digest" "$layer_size")]" ;;
    conflicting-sizes) layers="[$(descriptor "$layer_digest" "$layer_size"),$(descriptor "$layer_digest" "$((layer_size + 1))")]" ;;
    negative|fractional|string)
      case "$REGISTRY_LAYERS" in
        negative) layer_size=-1 ;;
        fractional) layer_size=1.5 ;;
        string) layer_size='"1"' ;;
      esac
      layers="[$(descriptor "$layer_digest" "$layer_size")]" ;;
    *) layers="[$(descriptor "$layer_digest" "$layer_size" "${LAYER_MEDIA_TYPE:-}")]" ;;
  esac
  printf '{"schemaVersion":2,"mediaType":"%s","config":%s,"layers":%s}\n' \
    "$manifest_media_type" "$(descriptor "$config_digest" "$config_size")" "$layers"
}
manifest_digest() {
  hash=$(printf '%s\n' "$1" | shasum -a 256) || return 7
  printf 'sha256:%s' "${hash%% *}"
}
child_descriptor() {
  child_size=$(printf '%s\n' "$1" | wc -c)
  child_size=$((child_size + ${CHILD_SIZE_DELTA:-0}))
  printf '{"mediaType":"%s","digest":"%s","size":%s,"platform":{"os":"linux","architecture":"%s"%s}}' \
    "$4" "$2" "$child_size" "$3" "${5:+,\"variant\":\"$5\"}"
}
case "$url" in
  https://auth.docker.io/*) printf '%s\n' '{"token":"test-token"}' ;;
  */manifests/*)
    [ "$method" = GET ] && [ -n "$out" ] && [ "$out" != /dev/null ] || exit 7
    amd_manifest_config=$amd_config
    amd_manifest_layer=$amd_layer
    amd_manifest_type=application/vnd.oci.image.manifest.v1+json
    arm_manifest_type=$amd_manifest_type
    amd_variant=

    case "${REGISTRY_LAYERS:-}" in
      duplicate) amd_manifest_config=$duplicate_config ;;
      ordered) amd_manifest_config=$ordered_config ;;
      swapped) amd_manifest_config=$swapped_config ;;
      empty-blob) amd_manifest_config=$empty_amd_config ;;
      plaintext-gzip) amd_manifest_layer=$plaintext_layer; amd_manifest_config=$plaintext_config ;;
      zip-gzip) amd_manifest_layer=$zip_layer; amd_manifest_config=$zip_config ;;
      short-header|short-payload|bad-checksum|bad-type|signed-base256|pax-*|gnu-*)
        read -r amd_manifest_layer amd_manifest_config < "$fixtures/$REGISTRY_LAYERS.descriptors" || exit 7 ;;
      plaintext-tar) amd_manifest_layer=$plaintext_diff_id; amd_manifest_config=$plaintext_config ;;
      zero-tar) amd_manifest_layer=$zero_layer; amd_manifest_config=$zero_config ;;
      truncated-gzip) amd_manifest_layer=$truncated_layer ;;
      uncompressed) amd_manifest_layer=$amd_diff_id ;;
      zstd) amd_manifest_layer=$zstd_layer ;;
    esac
    case "${REGISTRY_INDEX:-}" in
      amd-v3) amd_variant=v3; amd_manifest_config=$amd_v3_config ;;
      wrong-amd-variant) amd_variant=v1; amd_manifest_config=$amd_v3_config ;;
      invalid-rootfs) amd_manifest_config=$invalid_config ;;
      unsupported-rootfs) amd_manifest_config=$unsupported_rootfs_config ;;
      wrong-diffid) amd_manifest_config=$wrong_diffid_config ;;
    esac
    amd_manifest=$(manifest "$amd_manifest_layer" "$amd_manifest_config" "$amd_manifest_type") || exit 7
    arm_manifest_config=$arm_config
    [ "${REGISTRY_LAYERS:-}" != empty-blob ] || arm_manifest_config=$empty_arm_config
    [ "${REGISTRY_INDEX:-}" != wrong-arm-config ] || arm_manifest_config=$amd_config
    arm_manifest_layer=$arm_layer
    case "${REGISTRY_INDEX:-}" in
      shared-layer|shared-docker-layer|conflicting-shared-layer|shared-wrong-diffid)
        arm_manifest_layer=$amd_layer
        arm_manifest_config=$shared_arm_config
        [ "$REGISTRY_INDEX" != shared-wrong-diffid ] || arm_manifest_config=$arm_config ;;
    esac
    [ "${REGISTRY_INDEX:-}" != conflicting-shared-layer ] || LAYER_SIZE_DELTA=1
    if [ "${REGISTRY_INDEX:-}" = shared-docker-layer ]; then
      arm_manifest_type=application/vnd.docker.distribution.manifest.v2+json
      LAYER_MEDIA_TYPE=application/vnd.docker.image.rootfs.diff.tar.gzip
    fi
    arm_manifest=$(manifest "$arm_manifest_layer" "$arm_manifest_config" "$arm_manifest_type") || exit 7
    amd_digest=$(manifest_digest "$amd_manifest") || exit 7
    arm_digest=$(manifest_digest "$arm_manifest") || exit 7
    case "$url" in
      */"$amd_digest")
        if [ "${REGISTRY_INDEX:-}" = missing-child ]; then
          printf '404'
          exit 0
        fi
        if [ "${REGISTRY_INDEX:-}" = wrong-child-digest ]; then
          # Change only the placement of whitespace, preserving JSON and byte size.
          printf ' %s' "$amd_manifest" > "$out"
        else
          printf '%s\n' "$amd_manifest" > "$out"
        fi ;;
      */"$arm_digest") printf '%s\n' "$arm_manifest" > "$out" ;;
      */sha256:*) exit 7 ;;
      *)
        case "${REGISTRY_INDEX:-${url##*/}}" in
          single) printf '%s\n' "$amd_manifest" > "$out"; printf '200'; exit 0 ;;
        esac
        amd=$(child_descriptor "$amd_manifest" "$amd_digest" amd64 "$amd_manifest_type" "$amd_variant")
        arm=$(child_descriptor "$arm_manifest" "$arm_digest" arm64 "$arm_manifest_type")
        case "${REGISTRY_INDEX:-${url##*/}}" in
          both|amd-v3|wrong-amd-variant|missing-child|wrong-arm-config|wrong-child-digest|invalid-rootfs|unsupported-rootfs|wrong-diffid|shared-layer|shared-docker-layer|conflicting-shared-layer|shared-wrong-diffid) manifests="$amd,$arm" ;;
          arm64) manifests=$arm ;;
          *) manifests=$amd ;;
        esac
        printf '{"schemaVersion":2,"manifests":[%s]}\n' "$manifests" > "$out" ;;
    esac
    printf '200' ;;
  */blobs/*)
    [ "$location" = true ] || exit 7
    if [ -n "${BLOB_REQUESTS:-}" ]; then printf '%s\n' "$url" >> "$BLOB_REQUESTS"; fi
    digest=${url##*/}
    blob=$fixtures/blobs/$digest
    if [ -n "${LAYER_TRANSFER_LOG:-}" ] && [ "$digest" = "$amd_layer" ]; then
      printf '%s %s %s\n' "$speed_time" "$speed_limit" "$max_time" >> "$LAYER_TRANSFER_LOG"
    fi
    if [ "$method" = HEAD ]; then
      [ -f "$blob" ] || exit 7
      [ "$write_status" = false ] || printf '200'
      exit 0
    fi
    if [ "$digest" = "${MISSING_BLOB:-}" ]; then
      [ "$write_status" = false ] || printf '404'
      [ "$fail_http" = false ] || exit 22
      exit 0
    fi
    [ -f "$blob" ] || exit 7
    status=200
    exec 3>&1
    [ -z "$out" ] || exec 3>"$out"
    if [ "$range" = 0-0 ]; then
      status=206
      head -c 1 "$blob" >&3 || exit 7
    elif [ "$digest" = "${CORRUPT_BLOB:-}" ]; then
      head -c 1 "$blob" >&3 || exit 7
    else
      cat "$blob" >&3 || exit 7
      # A transfer error must fail even if every byte arrived before curl reported it.
      [ "$digest" != "${FAILED_TRANSFER_BLOB:-}" ] || exit 18
    fi
    [ "$write_status" = false ] || printf '%s' "$status" ;;
  *) exit 7 ;;
esac
REGISTRY
chmod +x "$registry"
verify_registry() {
  EXPECTED_PLATFORMS="$1" CURL="$registry" "$root/scripts/ci/verify-image.sh" getbusbar/busbar "$2" 1 0
}
t "image verifier accepts both expected platforms" verify_registry linux/amd64,linux/arm64 both
transfer_log=$tmp/layer-transfer
t "layer download succeeds with the default transfer settings" env LAYER_TRANSFER_LOG="$transfer_log" \
  EXPECTED_PLATFORMS=linux/amd64 CURL="$registry" "$root/scripts/ci/verify-image.sh" getbusbar/busbar single 1 0
t "layer download uses stall protection and a 600-second floor" has "$transfer_log" "30 1024 600"
t "layer download accepts transfer overrides" env LAYER_TRANSFER_LOG="$transfer_log" \
  VERIFY_IMAGE_BLOB_SPEED_TIME=20 VERIFY_IMAGE_BLOB_SPEED_LIMIT=2048 VERIFY_IMAGE_BLOB_MAX_TIME=900 \
  EXPECTED_PLATFORMS=linux/amd64 CURL="$registry" "$root/scripts/ci/verify-image.sh" getbusbar/busbar single 1 0
t "layer curl receives the configured limits" has "$transfer_log" "20 2048 900"
# Misdeclare the layer as 1 GiB to exercise its transfer budget without a large fixture.
env LAYER_SIZE_DELTA=1073741824 LAYER_TRANSFER_LOG="$transfer_log" \
  EXPECTED_PLATFORMS=linux/amd64 CURL="$registry" "$root/scripts/ci/verify-image.sh" getbusbar/busbar single 1 0 >/dev/null 2>&1
t "layer curl scales its transfer ceiling with the declared size" has "$transfer_log" "30 1024 1144"
for setting in VERIFY_IMAGE_BLOB_SPEED_TIME VERIFY_IMAGE_BLOB_SPEED_LIMIT VERIFY_IMAGE_BLOB_MAX_TIME; do
  out=$(env "$setting=0" CURL="$registry" "$root/scripts/ci/verify-image.sh" getbusbar/busbar single 1 0 2>&1); rc=$?
  printf '%s\n' "$out" > "$tmp/verify.log"
  t "image verifier rejects zero $setting" test "$rc" -eq 2
  t "image verifier identifies invalid $setting" has "$tmp/verify.log" "$setting must be a positive integer"
done
out=$(REGISTRY_LAYERS=empty-blob verify_registry linux/amd64,linux/arm64 both 2>&1); rc=$?
t "image verifier accepts an empty tar archive with the correct digest" test "$rc" -eq 0
blob_url=https://registry-1.docker.io/v2/getbusbar/busbar/blobs/$arm_layer
t "corrupt layer fixture serves HEAD 200" test "$(CORRUPT_BLOB=$arm_layer "$registry" --disable --location --head -o /dev/null -w '%{http_code}' "$blob_url")" = 200
t "corrupt layer fixture serves range GET 206" test "$(CORRUPT_BLOB=$arm_layer "$registry" --disable --location --range 0-0 -o /dev/null -w '%{http_code}' "$blob_url")" = 206
out=$(CORRUPT_BLOB=$arm_layer verify_registry linux/amd64,linux/arm64 both 2>&1); rc=$?
printf '%s\n' "$out" > "$tmp/verify.log"
t "image verifier rejects a truncated full GET despite HEAD and range success" test "$rc" -ne 0
t "image verifier reports the layer digest mismatch" has "$tmp/verify.log" "HTTP 200/blob-invalid"
out=$(FAILED_TRANSFER_BLOB=$arm_layer verify_registry linux/amd64,linux/arm64 both 2>&1); rc=$?
printf '%s\n' "$out" > "$tmp/verify.log"
t "image verifier rejects a transfer error with matching bytes" test "$rc" -ne 0
t "image verifier reports the transfer error" has "$tmp/verify.log" "HTTP 200/blob-missing"
out=$(verify_registry linux/amd64,linux/arm64 missing-platform 2>&1); rc=$?
printf '%s\n' "$out" > "$tmp/verify.log"
t "image verifier rejects HTTP 200 with a missing platform" test "$rc" -ne 0
t "image verifier reports the platform mismatch" has "$tmp/verify.log" platform-mismatch
out=$(REGISTRY_INDEX=wrong-arm-config verify_registry linux/amd64,linux/arm64 both 2>&1); rc=$?
printf '%s\n' "$out" > "$tmp/verify.log"
t "image verifier rejects an arm64 child with an amd64 config" test "$rc" -ne 0
t "image verifier reports the child config platform mismatch" has "$tmp/verify.log" "HTTP 200/platform-mismatch"
t "image verifier reads the platform from single-manifest image config" verify_registry linux/amd64 single
expect_registry_failure() {
  expected_status=$1
  shift
  if out=$(env EXPECTED_PLATFORMS=linux/amd64,linux/arm64 CURL="$registry" "$@" "$root/scripts/ci/verify-image.sh" getbusbar/busbar fixture 1 0 2>&1); then
    return 1
  fi
  printf '%s\n' "$out" > "$tmp/verify.log"
  has "$tmp/verify.log" "HTTP $expected_status"
}
t "image verifier rejects an amd64/v3-only descriptor for baseline amd64" \
  expect_registry_failure 200/platform-mismatch REGISTRY_INDEX=amd-v3
t "image verifier accepts amd64/v3 when explicitly requested" \
  env REGISTRY_INDEX=amd-v3 EXPECTED_PLATFORMS=linux/amd64/v3,linux/arm64 CURL="$registry" \
  "$root/scripts/ci/verify-image.sh" getbusbar/busbar fixture 1 0
t "image verifier rejects a baseline amd64 descriptor with an amd64/v3 config" \
  expect_registry_failure 200/platform-mismatch REGISTRY_INDEX=wrong-amd-variant
t "image verifier rejects modified child manifest bytes of the same size" \
  expect_registry_failure 200/manifest-digest-or-size-mismatch REGISTRY_INDEX=wrong-child-digest BLOB_REQUESTS="$tmp/blob-requests"
t "image verifier rejects an incorrect child size with matching digest" \
  expect_registry_failure 200/manifest-digest-or-size-mismatch REGISTRY_INDEX=both CHILD_SIZE_DELTA=1 BLOB_REQUESTS="$tmp/blob-requests"
t "invalid child manifests prevent requests for image blobs" test ! -e "$tmp/blob-requests"
t "image verifier accepts repeated descriptors with matching sizes" \
  env BLOB_REQUESTS="$tmp/duplicate-requests" REGISTRY_LAYERS=duplicate REGISTRY_INDEX=single \
    EXPECTED_PLATFORMS=linux/amd64 CURL="$registry" "$root/scripts/ci/verify-image.sh" getbusbar/busbar fixture 1 0
t "image verifier downloads a repeated layer only once" \
  test "$(grep -Fc "$amd_layer" "$tmp/duplicate-requests")" -eq 1
t "image verifier rejects an empty rootfs with one manifest layer" \
  expect_registry_failure 200/config-invalid REGISTRY_INDEX=invalid-rootfs
t "image verifier rejects an unsupported rootfs type with matching DiffIDs" \
  expect_registry_failure 200/config-invalid REGISTRY_INDEX=unsupported-rootfs
t "image verifier rejects a stored digest used as the DiffID of a gzip layer" \
  expect_registry_failure 200/diffid-mismatch REGISTRY_INDEX=wrong-diffid
t "image verifier rejects a truncated gzip stream with the expected compressed digest and size" \
  expect_registry_failure 200/blob-invalid REGISTRY_INDEX=both REGISTRY_LAYERS=truncated-gzip
t "image verifier rejects gzip plaintext with matching descriptors and DiffID" \
  expect_registry_failure 200/blob-invalid REGISTRY_INDEX=both REGISTRY_LAYERS=plaintext-gzip
t "image verifier rejects a gzip ZIP archive with matching descriptors and DiffID" \
  expect_registry_failure 200/blob-invalid REGISTRY_INDEX=both REGISTRY_LAYERS=zip-gzip
for variant in short-header short-payload bad-checksum bad-type $pax_invalid; do
  t "image verifier rejects tar fixture $variant with matching descriptors and DiffID" \
    expect_registry_failure 200/blob-invalid REGISTRY_INDEX=both REGISTRY_LAYERS="$variant"
done
for variant in $pax_valid; do
  t "image verifier accepts tar fixture $variant with matching descriptors and DiffID" \
    env REGISTRY_LAYERS="$variant" EXPECTED_PLATFORMS=linux/amd64,linux/arm64 CURL="$registry" \
      "$root/scripts/ci/verify-image.sh" getbusbar/busbar both 1 0
done
t "image verifier accepts a signed checksum and GNU base-256 size with block-aligned EOF" \
  env REGISTRY_LAYERS=signed-base256 EXPECTED_PLATFORMS=linux/amd64,linux/arm64 CURL="$registry" \
    "$root/scripts/ci/verify-image.sh" getbusbar/busbar both 1 0
t "image verifier rejects uncompressed plaintext with matching descriptors and DiffID" \
  expect_registry_failure 200/blob-invalid REGISTRY_INDEX=both REGISTRY_LAYERS=plaintext-tar \
    LAYER_MEDIA_TYPE=application/vnd.oci.image.layer.v1.tar
t "image verifier rejects a zero-byte stream declared as tar" \
  expect_registry_failure 200/blob-invalid REGISTRY_INDEX=both REGISTRY_LAYERS=zero-tar \
    LAYER_MEDIA_TYPE=application/vnd.oci.image.layer.v1.tar
t "image verifier accepts Docker gzip layers" \
  env LAYER_MEDIA_TYPE=application/vnd.docker.image.rootfs.diff.tar.gzip \
    EXPECTED_PLATFORMS=linux/amd64,linux/arm64 CURL="$registry" \
    "$root/scripts/ci/verify-image.sh" getbusbar/busbar both 1 0
t "image verifier accepts an uncompressed Docker layer" \
  env REGISTRY_LAYERS=uncompressed LAYER_MEDIA_TYPE=application/vnd.docker.image.rootfs.diff.tar \
    EXPECTED_PLATFORMS=linux/amd64 CURL="$registry" \
    "$root/scripts/ci/verify-image.sh" getbusbar/busbar single 1 0
if [ -n "$zstd_layer" ]; then
  t "image verifier accepts a zstd layer with a matching DiffID" \
    env REGISTRY_LAYERS=zstd LAYER_MEDIA_TYPE=application/vnd.oci.image.layer.v1.tar+zstd \
      EXPECTED_PLATFORMS=linux/amd64 CURL="$registry" \
      "$root/scripts/ci/verify-image.sh" getbusbar/busbar single 1 0
else
  t "image verifier reports unavailable zstd decompression" \
    expect_registry_failure 200/unsupported-layer-compression REGISTRY_INDEX=both \
      LAYER_MEDIA_TYPE=application/vnd.oci.image.layer.v1.tar+zstd
fi
t "image verifier accepts distinct DiffIDs in manifest order" \
  env REGISTRY_LAYERS=ordered REGISTRY_INDEX=single EXPECTED_PLATFORMS=linux/amd64 CURL="$registry" \
    "$root/scripts/ci/verify-image.sh" getbusbar/busbar fixture 1 0
t "image verifier rejects the same DiffIDs in reverse order" \
  expect_registry_failure 200/diffid-mismatch REGISTRY_INDEX=both REGISTRY_LAYERS=swapped
t "image verifier fails closed for an unknown layer media type" \
  expect_registry_failure 200/unsupported-layer-media-type REGISTRY_INDEX=both LAYER_MEDIA_TYPE=application/unknown
t "image verifier rejects a shared layer with a conflicting DiffID" \
  expect_registry_failure 200/diffid-mismatch REGISTRY_INDEX=shared-wrong-diffid BLOB_REQUESTS="$tmp/shared-wrong-requests"
t "image verifier checks the conflicting DiffID without downloading the shared layer again" \
  test "$(grep -Fc "$amd_layer" "$tmp/shared-wrong-requests")" -eq 1
t "image verifier accepts a layer shared across both architectures" \
  env BLOB_REQUESTS="$tmp/shared-requests" REGISTRY_INDEX=shared-layer EXPECTED_PLATFORMS=linux/amd64,linux/arm64 \
    CURL="$registry" "$root/scripts/ci/verify-image.sh" getbusbar/busbar fixture 1 0
t "image verifier downloads a shared layer only once" \
  test "$(grep -Fc "$amd_layer" "$tmp/shared-requests")" -eq 1
t "image verifier accepts a shared gzip layer across OCI and Docker manifests" \
  env BLOB_REQUESTS="$tmp/shared-docker-requests" REGISTRY_INDEX=shared-docker-layer \
    EXPECTED_PLATFORMS=linux/amd64,linux/arm64 CURL="$registry" \
    "$root/scripts/ci/verify-image.sh" getbusbar/busbar fixture 1 0
t "image verifier downloads the shared OCI and Docker layer only once" \
  test "$(grep -Fc "$amd_layer" "$tmp/shared-docker-requests")" -eq 1
t "image verifier rejects a conflicting size across architectures" \
  expect_registry_failure 200/blob-invalid REGISTRY_INDEX=conflicting-shared-layer BLOB_REQUESTS="$tmp/conflict-requests"
t "image verifier rejects a conflicting size before requesting the layer again" \
  test "$(grep -Fc "$amd_layer" "$tmp/conflict-requests")" -eq 1
t "image verifier rejects a negative child descriptor size" \
  expect_registry_failure 200/platform-mismatch REGISTRY_INDEX=both CHILD_SIZE_DELTA=-9999
for manifest_mode in both single; do
  case "$manifest_mode" in
    both) expected=linux/amd64,linux/arm64; missing=$arm_layer; config=$arm_config ;;
    single) expected=linux/amd64; missing=$amd_layer; config=$amd_config ;;
  esac
  out=$(MISSING_BLOB="$missing" verify_registry "$expected" "$manifest_mode" 2>&1); rc=$?
  printf '%s\n' "$out" > "$tmp/verify.log"
  t "image verifier rejects missing layer in $manifest_mode" test "$rc" -ne 0
  t "image verifier reports missing layer status in $manifest_mode" has "$tmp/verify.log" "HTTP 200/blob-missing"
  out=$(CORRUPT_BLOB="$config" verify_registry "$expected" "$manifest_mode" 2>&1); rc=$?
  printf '%s\n' "$out" > "$tmp/verify.log"
  t "image verifier rejects a config digest mismatch in $manifest_mode" test "$rc" -ne 0
  t "image verifier reports a config digest mismatch in $manifest_mode" has "$tmp/verify.log" "HTTP 200/blob-invalid"
  for override in CONFIG_SIZE_DELTA=1 LAYER_SIZE_DELTA=1 REGISTRY_LAYERS=conflicting-sizes; do
    t "image verifier rejects $override with matching digests in $manifest_mode" \
      expect_registry_failure 200/blob-invalid REGISTRY_INDEX="$manifest_mode" EXPECTED_PLATFORMS="$expected" "$override"
  done
  t "image verifier rejects a negative config size in $manifest_mode" \
    expect_registry_failure 200/malformed-manifest REGISTRY_INDEX="$manifest_mode" EXPECTED_PLATFORMS="$expected" CONFIG_SIZE_DELTA=-9999
  for invalid in empty malformed unbounded negative fractional string; do
    out=$(REGISTRY_LAYERS="$invalid" verify_registry "$expected" "$manifest_mode" 2>&1); rc=$?
    printf '%s\n' "$out" > "$tmp/verify.log"
    t "image verifier rejects $invalid layers in $manifest_mode" test "$rc" -ne 0
    t "image verifier reports malformed manifest for $invalid layers in $manifest_mode" has "$tmp/verify.log" "HTTP 200/malformed-manifest"
  done
done

if [ "${1:-}" != --without-helm ] && command -v helm >/dev/null 2>&1; then
  setup
  # Skip the verifier's retry delays while keeping its production entry point.
  mkdir "$tmp/no-wait"
  printf '#!/bin/sh\nexit 0\n' > "$tmp/no-wait/sleep"
  chmod +x "$tmp/no-wait/sleep"
  out=$(publish VERIFY_IMAGE_BIN= REGISTRY="$registry" REGISTRY_INDEX=arm64 PATH="$tmp/no-wait:$PATH"); rc=$?
  printf '%s\n' "$out" > "$tmp/publish.log"
  t "e2e real verifier rejects an arm64-only HTTP 200 index" test "$rc" -ne 0
  t "e2e real verifier reports the missing platform" has "$tmp/publish.log" "HTTP 200/platform-mismatch"
  t "e2e publisher reports default image verification failure" has "$tmp/publish.log" "default image verification failed"
  t "e2e publisher only reads the served index" only_index_requested

  out=$(publish VERIFY_IMAGE_BIN= REGISTRY="$registry" REGISTRY_INDEX=missing-child PATH="$tmp/no-wait:$PATH"); rc=$?
  printf '%s\n' "$out" > "$tmp/publish.log"
  t "e2e real verifier rejects an index with an unavailable amd64 child" test "$rc" -ne 0
  t "e2e real verifier reports the child manifest HTTP status" has "$tmp/publish.log" "HTTP 200/child-missing/404"
  t "e2e missing child only reads the served index" only_index_requested

  out=$(publish VERIFY_IMAGE_BIN= REGISTRY="$registry" REGISTRY_INDEX=wrong-arm-config PATH="$tmp/no-wait:$PATH"); rc=$?
  printf '%s\n' "$out" > "$tmp/publish.log"
  t "e2e refuses publish when the arm64 child config says amd64" test "$rc" -ne 0
  t "e2e reports the child config platform mismatch" has "$tmp/publish.log" "HTTP 200/platform-mismatch"
  t "e2e reports image verification failure for the mismatched config" has "$tmp/publish.log" "default image verification failed"
  t "e2e mismatched config only reads the served index" only_index_requested

  out=$(publish VERIFY_IMAGE_BIN= REGISTRY="$registry" REGISTRY_INDEX=invalid-rootfs PATH="$tmp/no-wait:$PATH"); rc=$?
  printf '%s\n' "$out" > "$tmp/publish.log"
  t "e2e refuses publish when the config declares too few diff IDs" test "$rc" -ne 0
  t "e2e reports the invalid rootfs" has "$tmp/publish.log" "HTTP 200/config-invalid"
  t "e2e invalid rootfs only reads the served index" only_index_requested

  for archive in plaintext-gzip zip-gzip; do
    out=$(publish VERIFY_IMAGE_BIN= REGISTRY="$registry" REGISTRY_INDEX=both \
      REGISTRY_LAYERS="$archive" PATH="$tmp/no-wait:$PATH"); rc=$?
    printf '%s\n' "$out" > "$tmp/publish.log"
    t "e2e refuses publish for $archive with matching descriptors and DiffID" test "$rc" -ne 0
    t "e2e reports the invalid $archive layer archive" has "$tmp/publish.log" "HTTP 200/blob-invalid"
    t "e2e $archive only reads the served index" only_index_requested
  done

  for mode in unsupported-rootfs wrong-diffid; do
    case "$mode" in
      unsupported-rootfs) expected_status=200/config-invalid ;;
      wrong-diffid) expected_status=200/diffid-mismatch ;;
    esac
    out=$(publish VERIFY_IMAGE_BIN= REGISTRY="$registry" REGISTRY_INDEX="$mode" PATH="$tmp/no-wait:$PATH"); rc=$?
    printf '%s\n' "$out" > "$tmp/publish.log"
    t "e2e refuses publish for $mode" test "$rc" -ne 0
    t "e2e reports $expected_status for $mode" has "$tmp/publish.log" "HTTP $expected_status"
    t "e2e $mode only reads the served index" only_index_requested
  done

  out=$(publish VERIFY_IMAGE_BIN= REGISTRY="$registry" REGISTRY_INDEX=both \
    CORRUPT_BLOB="$arm_layer" PATH="$tmp/no-wait:$PATH"); rc=$?
  printf '%s\n' "$out" > "$tmp/publish.log"
  t "e2e refuses publish when a truncated full GET follows successful HEAD and range requests" test "$rc" -ne 0
  t "e2e reports the arm64 layer digest mismatch" has "$tmp/publish.log" "HTTP 200/blob-invalid"
  t "e2e reports the default image verification failure" has "$tmp/publish.log" "default image verification failed"
  t "e2e arm64 layer GET failure only reads the served index" only_index_requested

  for mismatch in child-digest child-size config-size layer-size; do
    case "$mismatch" in
      child-digest) mode=wrong-child-digest; override=CHILD_SIZE_DELTA=0; status=manifest-digest-or-size-mismatch ;;
      child-size) mode=both; override=CHILD_SIZE_DELTA=1; status=manifest-digest-or-size-mismatch ;;
      config-size) mode=both; override=CONFIG_SIZE_DELTA=1; status=blob-invalid ;;
      layer-size) mode=both; override=LAYER_SIZE_DELTA=1; status=blob-invalid ;;
    esac
    out=$(publish VERIFY_IMAGE_BIN= REGISTRY="$registry" REGISTRY_INDEX="$mode" \
      "$override" PATH="$tmp/no-wait:$PATH"); rc=$?
    printf '%s\n' "$out" > "$tmp/publish.log"
    t "e2e refuses publish on $mismatch mismatch" test "$rc" -ne 0
    t "e2e reports verifier status for $mismatch mismatch" has "$tmp/publish.log" "HTTP 200/$status"
    t "e2e $mismatch mismatch only reads the served index" only_index_requested
  done

  for manifest_mode in both single; do
    case "$manifest_mode" in
      both) expected=linux/amd64,linux/arm64; missing=$arm_layer ;;
      single) expected=linux/amd64; missing=$amd_layer ;;
    esac
    out=$(publish VERIFY_IMAGE_BIN= REGISTRY="$registry" REGISTRY_INDEX="$manifest_mode" \
      EXPECTED_PLATFORMS="$expected" MISSING_BLOB="$missing" PATH="$tmp/no-wait:$PATH"); rc=$?
    printf '%s\n' "$out" > "$tmp/publish.log"
    t "e2e refuses publish for missing layer in $manifest_mode" test "$rc" -ne 0
    t "e2e reports missing layer status in $manifest_mode" has "$tmp/publish.log" "HTTP 200/blob-missing"
    t "e2e reports image verification failure in $manifest_mode" has "$tmp/publish.log" "default image verification failed"
    t "e2e missing layer in $manifest_mode only reads the served index" only_index_requested
  done

  out=$(publish VERIFY_IMAGE_BIN= REGISTRY="$registry" REGISTRY_INDEX=both); rc=$?
  [ "$rc" -eq 0 ] || printf '%s\n' "$out" | sed 's/^/  publish: /'
  t "e2e real verifier permits publication with both platforms" test "$rc" -eq 0
  t "e2e publisher uploads the multi-arch chart" test -f "$tmp/store/busbar-$version.tgz"
  t "e2e publisher indexes the multi-arch chart" has "$tmp/store/index.yaml" "version: $version"
fi

[ $fails -eq 0 ] || { echo "$fails failure(s)"; exit 1; }
echo "all passed"
