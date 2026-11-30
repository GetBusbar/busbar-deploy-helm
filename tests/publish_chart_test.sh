#!/bin/sh
# Tests for the chart publish path: CI job shape, every refusal in scripts/ci/publish_chart.sh, and an
# end-to-end publish against a local bare repository standing in for the GitLab remote.
# Run: sh tests/publish_chart_test.sh   (needs helm and git on PATH)
set -u
root=$(cd "$(dirname "$0")/.." && pwd)
script=$root/scripts/ci/publish_chart.sh
ci=$root/.gitlab-ci.yml
version=$(sed -n 's/^version:[[:space:]]*//p' "$root/charts/busbar/Chart.yaml" | head -n 1)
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
t "chart-tests does not publish"   job_lacks chart-tests publish_chart.sh
t "chart-install does not publish" job_lacks chart-install publish_chart.sh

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

# --- end to end
if ! command -v helm >/dev/null 2>&1; then
  bad "helm is required for the end-to-end cases"
else
  gitenv="GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid"
  setup() { # fresh remote + work checkout detached at the chart tag
    rm -rf "$tmp/remote.git" "$tmp/work"
    git init -q --bare -b main "$tmp/remote.git"
    mkdir -p "$tmp/work/docs" "$tmp/work/scripts/ci"
    cp -R "$root/charts" "$tmp/work/charts"
    rm -rf "$tmp/work/charts/busbar/tests"
    cp "$root/docs/index.yaml" "$tmp/work/docs/"
    cp "$script" "$tmp/work/scripts/ci/"
    (
      cd "$tmp/work" && export $gitenv &&
      git init -q -b main && git add -A && git commit -q -m release &&
      git remote add origin "$tmp/remote.git" &&
      git push -q origin main && git push -q origin main:dev &&
      git tag "chart-v$version" && git checkout -q --detach "chart-v$version"
    )
  }
  publish() { (cd "$tmp/work" && env -i PATH="$PATH" HOME="$tmp" $gitenv CI_COMMIT_TAG="chart-v$version" CI_COMMIT_REF_PROTECTED=true sh scripts/ci/publish_chart.sh 2>&1); }
  dev_show() { git -C "$tmp/remote.git" show "dev:$1"; }

  setup
  out=$(publish); rc=$?
  t "e2e publish succeeds" test $rc -eq 0
  t "e2e dev has the package" sh -c "git -C '$tmp/remote.git' cat-file -e 'dev:docs/busbar-$version.tgz'"
  dev_show docs/index.yaml > "$tmp/index.yaml"
  t "e2e index has the new url" has "$tmp/index.yaml" "https://getbusbar.github.io/busbar-deploy-helm/busbar-$version.tgz"
  t "e2e index keeps 0.2.10" has "$tmp/index.yaml" "version: 0.2.10"
  t "e2e main untouched" sh -c "! git -C '$tmp/remote.git' ls-tree -r --name-only main | grep -q '\.tgz'"
  out=$(publish); rc=$?
  t "e2e refuses republish" sh -c "[ $rc -ne 0 ] && printf '%s' '$out' | grep -Fq 'already published'"

  setup
  (cd "$tmp/work" && export $gitenv && echo x > extra && git add extra && git commit -q -m off-main && git tag -f "chart-v$version")
  out=$(publish); rc=$?
  t "e2e refuses a tag not on main" sh -c "[ $rc -ne 0 ] && printf '%s' '$out' | grep -Fq main"
fi

[ $fails -eq 0 ] || { echo "$fails failure(s)"; exit 1; }
echo "all passed"
