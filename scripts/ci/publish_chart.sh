#!/bin/sh
# Publishes the chart to the Helm repository served by GitHub Pages
# (https://getbusbar.github.io/busbar-deploy-helm, source: branch dev, folder /docs of the GitHub mirror).
#
# Runs only for a protected tag chart-vX.Y.Z whose commit is on main and whose version is the one in
# charts/busbar/Chart.yaml. It packages the chart, merges the new entry into docs/index.yaml (earlier
# releases stay as they are) and commits busbar-<version>.tgz + the index to dev. Nothing is pushed to
# GitHub from here: the existing GitLab push mirror carries dev there. A version is published once.
#
# Needs: helm on PATH; in CI, CI_JOB_TOKEN for the push to the origin remote.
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
chart_version=$(sed -n 's/^version:[[:space:]]*//p' "$root/charts/busbar/Chart.yaml" | head -n 1)
[ "$chart_version" = "$version" ] || fail "refusing: tag says $version but charts/busbar/Chart.yaml says '$chart_version'"

remote=${PUBLISH_REMOTE:-origin}
if [ -n "${CI_JOB_TOKEN:-}" ]; then
  # The token goes in an environment-supplied header, never in argv or a URL.
  auth=$(printf 'gitlab-ci-token:%s' "$CI_JOB_TOKEN" | base64 | tr -d '\n')
  export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=http.extraHeader GIT_CONFIG_VALUE_0="Authorization: Basic $auth"
fi

export GIT_AUTHOR_NAME=${GIT_AUTHOR_NAME:-"busbar chart publisher"} GIT_AUTHOR_EMAIL=${GIT_AUTHOR_EMAIL:-support@getbusbar.com}
export GIT_COMMITTER_NAME=${GIT_COMMITTER_NAME:-$GIT_AUTHOR_NAME} GIT_COMMITTER_EMAIL=${GIT_COMMITTER_EMAIL:-$GIT_AUTHOR_EMAIL}
git -C "$root" fetch --quiet "$remote" "+refs/heads/main:refs/remotes/$remote/main" "+refs/heads/dev:refs/remotes/$remote/dev"
git -C "$root" merge-base --is-ancestor HEAD "refs/remotes/$remote/main" \
  || fail "refusing: the tagged commit is not on main (charts are published from final, main-reachable tags only)"

out=$(mktemp -d)
cleanup() { git -C "$root" worktree remove --force "$out/dev" >/dev/null 2>&1 || true; rm -rf "$out"; }
trap cleanup EXIT
helm package "$root/charts/busbar" --destination "$out" >/dev/null
[ -f "$out/busbar-$version.tgz" ] || fail "helm package did not produce busbar-$version.tgz"

# Publish onto dev's current docs/ (not the tag's copy), as a fast-forward commit from a separate worktree.
git -C "$root" worktree add --quiet --detach "$out/dev" "refs/remotes/$remote/dev"
site="$out/dev/docs"
if [ -e "$site/busbar-$version.tgz" ] || grep -Eq "^[[:space:]]+version:[[:space:]]+\"?$version\"?\$" "$site/index.yaml"; then
  fail "refusing: chart $version is already published"
fi
mkdir "$out/pkg"
mv "$out/busbar-$version.tgz" "$out/pkg/"
helm repo index "$out/pkg" --url https://getbusbar.github.io/busbar-deploy-helm --merge "$site/index.yaml"
cp "$out/pkg/busbar-$version.tgz" "$out/pkg/index.yaml" "$site/"
git -C "$out/dev" add docs/index.yaml "docs/busbar-$version.tgz"
git -C "$out/dev" commit --quiet -m "Publish chart busbar $version"
git -C "$out/dev" push --quiet "$remote" HEAD:dev
echo "published busbar chart $version to dev docs/"
