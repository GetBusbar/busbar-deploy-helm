#!/bin/sh
# Tests for the chart publish path: CI job shape, every refusal in scripts/ci/publish_chart.sh, and an
# end-to-end publish against a local bare repository standing in for the GitLab remote.
# Run: sh tests/publish_chart_test.sh   (needs helm and git on PATH)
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
t "publish: protected runner"    job_has chart-publish "tags: [native-protected]"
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

# --- transition: the old GitHub Pages URL still answers (docs/ on dev), pointing at the new repository
t "docs index: no chart url on GitHub releases"  lacks "$root/docs/index.yaml" "releases/download"
t "docs index: has the charts"                  has "$root/docs/index.yaml" "https://getbusbar.com/helm/busbar-0.2.10.tgz"
t "docs redirect page: meta refresh"            has "$root/docs/index.html" 'http-equiv="refresh" content="0; url=https://getbusbar.com/helm/"'
t "docs redirect page: link and canonical"      has "$root/docs/index.html" 'rel="canonical" href="https://getbusbar.com/helm/"'

# --- end to end against a stub curl standing in for the site Worker and GitHub
# The stub serves GET <repo>/<name> from $STORE, accepts one write-once PUT <upload>/<name> into it (409 if present),
# serves GitHub release URLs from $GH, and checks that the PUT carried the bearer header.
stub=$tmp/stubcurl
cat > "$stub" <<'STUB'
#!/bin/sh
method=GET out= wout= data= hdr=
while [ $# -gt 0 ]; do
  case "$1" in
    -X) method=$2; shift ;;
    --output|-o) out=$2; shift ;;
    --write-out) wout=$2; shift ;;
    --data-binary) data=${2#@}; shift ;;
    -H) case "$2" in @*) hdr=${2#@} ;; esac; shift ;;
    -*) ;;
    *) url=$1 ;;
  esac
  shift
done
name=${url##*/}
case "$url" in
  https://github.com/*) f=$GH/$name ;;
  http://r2.test/helm/*) f=$STORE/$name ;;
  http://r2.test/upload/*) f=$STORE/$name ;;
  *) echo "stubcurl: unexpected url $url" >&2; exit 7 ;;
esac
if [ "$method" = PUT ]; then
  grep -Fq "Bearer $BUSBAR_DL_TOKEN" "$hdr" || { echo "stubcurl: no bearer on the PUT" >&2; exit 22; }
  [ ! -e "$f" ] || [ "$name" = index.yaml ] || exit 22 # only the index is replaceable, as at the Worker
  cp "$data" "$f"; echo "$name" >> "$STORE/.puts"
  [ -z "$wout" ] || printf '%s' "200"
  exit 0
fi
if [ -f "$f" ]; then code=200; [ -z "$out" ] || cp "$f" "$out"; else code=404; fi
[ -z "$wout" ] || printf '%s' "$code"
[ "$code" = 200 ] || [ -n "$wout" ] || exit 22
exit 0
STUB
chmod +x "$stub"

if ! command -v helm >/dev/null 2>&1; then
  bad "helm is required for the end-to-end cases"
else
  gitenv="GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid"
  setup() { # fresh remote + work checkout detached at the chart tag, a fresh empty R2 store and GitHub
    rm -rf "$tmp/remote.git" "$tmp/work" "$tmp/store" "$tmp/gh"
    mkdir "$tmp/store" "$tmp/gh"
    git init -q --bare -b main "$tmp/remote.git"
    mkdir -p "$tmp/work/docs" "$tmp/work/scripts/ci"
    cp -R "$root/charts" "$tmp/work/charts"
    rm -rf "$tmp/work/charts/busbar/tests"
    cp "$script" "$tmp/work/scripts/ci/"
    # One backfillable old chart, as the real docs/index.yaml has (its bytes and digest are the stub's).
    printf 'old chart bytes' > "$tmp/gh/busbar-0.2.10.tgz"
    dg=$(shasum -a 256 "$tmp/gh/busbar-0.2.10.tgz" | cut -d' ' -f1)
    {
      echo 'apiVersion: v1'; echo 'entries:'; echo '  busbar:'; echo '  - apiVersion: v2'; echo '    appVersion: 1.5.5'
      echo "    digest: $dg"; echo '    name: busbar'; echo '    urls:'
      echo "    - https://getbusbar.com/helm/busbar-0.2.10.tgz"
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
    sh scripts/ci/publish_chart.sh 2>&1); }

  setup
  out=$(publish); rc=$?
  [ $rc -eq 0 ] || printf "%s\n" "$out" | sed "s/^/  publish: /"
  t "e2e first publish succeeds" test $rc -eq 0
  t "e2e uploads the chart" test -f "$tmp/store/busbar-$version.tgz"
  t "e2e backfills the GitHub chart" test -f "$tmp/store/busbar-0.2.10.tgz"
  t "e2e uploads the index last" sh -c "[ \"\$(tail -n 1 '$tmp/store/.puts')\" = index.yaml ]"
  t "e2e pushes nothing to git" sh -c "! git -C '$tmp/remote.git' rev-parse -q --verify dev"
  t "e2e index has the new url" has "$tmp/store/index.yaml" "http://r2.test/helm/busbar-$version.tgz"
  t "e2e index keeps 0.2.10 on the new host" has "$tmp/store/index.yaml" "http://r2.test/helm/busbar-0.2.10.tgz"
  t "e2e index has no github release url" lacks "$tmp/store/index.yaml" "releases/download"
  out=$(publish); rc=$?
  t "e2e refuses republish" sh -c "[ $rc -ne 0 ] && printf '%s' '$out' | grep -Fq 'already published'"

  # A later chart: the served index is the base and nothing is backfilled.
  setup
  cp "$tmp/gh/busbar-0.2.10.tgz" "$tmp/store/busbar-0.2.10.tgz"
  printf 'apiVersion: v1\nentries:\n  busbar:\n  - apiVersion: v2\n    name: busbar\n    urls:\n    - http://r2.test/helm/busbar-0.2.10.tgz\n    version: 0.2.10\n' > "$tmp/store/index.yaml"
  out=$(publish); rc=$?
  [ $rc -eq 0 ] || printf "%s\n" "$out" | sed "s/^/  publish: /"
  t "e2e later publish succeeds" test $rc -eq 0
  t "e2e later publish puts only chart and index" sh -c "[ \"\$(tr '\n' ' ' < '$tmp/store/.puts')\" = 'busbar-$version.tgz index.yaml ' ]"
  t "e2e index keeps the earlier entry" has "$tmp/store/index.yaml" "version: 0.2.10"

  # A backfill chart that does not match its index digest is refused before anything is uploaded.
  setup
  printf 'tampered' > "$tmp/gh/busbar-0.2.10.tgz"
  out=$(publish); rc=$?
  t "e2e refuses a backfill digest mismatch" sh -c "[ $rc -ne 0 ] && printf '%s' '$out' | grep -Fq 'digest'"
  t "e2e uploads nothing after a mismatch" test ! -e "$tmp/store/index.yaml"

  # No id_token, no publish.
  setup
  out=$(cd "$tmp/work" && env -i PATH="$PATH" HOME="$tmp" $gitenv CI_COMMIT_TAG="chart-v$version" CI_COMMIT_REF_PROTECTED=true sh scripts/ci/publish_chart.sh 2>&1); rc=$?
  t "e2e refuses without BUSBAR_DL_TOKEN" sh -c "[ $rc -ne 0 ] && printf '%s' '$out' | grep -Fq 'BUSBAR_DL_TOKEN'"

  setup
  (cd "$tmp/work" && export $gitenv && echo x > extra && git add extra && git commit -q -m off-main && git tag -f "chart-v$version")
  out=$(publish); rc=$?
  t "e2e refuses a tag not on main" sh -c "[ $rc -ne 0 ] && printf '%s' '$out' | grep -Fq main"
fi

[ $fails -eq 0 ] || { echo "$fails failure(s)"; exit 1; }
echo "all passed"
