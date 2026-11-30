#!/bin/sh
# Sourced by the CI jobs (`. scripts/ci/tools.sh`) and by chart_install.sh: pinned helm on PATH from a per-job dir.
# Every download is checked against a SHA-256 pinned here (the publisher's posted digest for that exact version,
# copied so a compromised download origin cannot serve a matching checksum).
# chart-tests and chart-publish run on the Mac host (darwin-arm64); chart-install in a Linux VM (linux-arm64).
set -eu
# The bootstrap tools (curl, shasum/sha256sum, tar, mktemp, mkdir, chmod) resolve only from the read-only system
# directories, never from the inherited PATH: an unprotected job on the same host could otherwise plant a fake curl
# or an always-passing shasum earlier on PATH (e.g. /opt/homebrew/bin) and get an unverified helm trusted.
ci_sys_path=/usr/bin:/bin:/usr/sbin:/sbin
ci_inherited_path=$PATH
PATH=$ci_sys_path
case "$(uname -s)" in
  Darwin) os=darwin; helm_sha=31513e1193da4eb4ae042eb5f98ef9aca7890cfa136f4707c8d4f70e2115bef6
    sha256_check() { /usr/bin/shasum -a 256 -c -; } ;;
  *) os=linux; helm_sha=440cf7add0aee27ebc93fada965523c1dc2e0ab340d4348da2215737fc0d76ad
    sha256_check() { /usr/bin/sha256sum -c -; } ;;
esac
# Per-job dir: never a path another job (e.g. an unprotected branch job on the same host) wrote. The job's
# after_script (*tools_cleanup) removes it by its job-id-scoped name.
chart_tools="$(mktemp -d "${TMPDIR:-/tmp}/chart-tools.$CI_JOB_ID.XXXXXX")"
export chart_tools
# fetch_verified URL SHA256 DEST: download URL to DEST and check it against the pinned SHA256. The subshell body
# re-locks PATH, so later callers (install_unittest, chart_install.sh) get the same system-only download tools.
fetch_verified() (
  PATH=$ci_sys_path
  /usr/bin/curl --disable --connect-timeout 10 --max-time 120 --fail --silent --show-error --location "$1" -o "$3"
  printf '%s  %s\n' "$2" "$3" | sha256_check
)
fetch_verified "https://get.helm.sh/helm-v3.19.0-$os-arm64.tar.gz" "$helm_sha" "$chart_tools/helm.tar.gz"
tar -xzf "$chart_tools/helm.tar.gz" -C "$chart_tools"
export HELM_PLUGINS="$chart_tools/plugins"

if [ "$os" = darwin ]; then
  fetch_verified https://github.com/jqlang/jq/releases/download/jq-1.8.2/jq-macos-arm64 \
    2d75340ba57a4b4b4c8708a21c2dc8e958a48aaa8bba13b27f77f6e4c0eca07e "$chart_tools/$os-arm64/jq"
  chmod +x "$chart_tools/$os-arm64/jq"
fi
# Bootstrap done: the verified tools first, then the job's own PATH for its later steps (cargo, ruby, ...).
export PATH="$chart_tools/$os-arm64:$ci_inherited_path"

# The helm-unittest release tarball (binary + plugin.yaml) unpacked straight into HELM_PLUGINS: no install hook runs,
# and the bytes are checked against a pinned digest rather than a movable git tag. macOS build: chart-tests only.
install_unittest() (
  PATH=$ci_sys_path
  fetch_verified https://github.com/helm-unittest/helm-unittest/releases/download/v1.0.3/helm-unittest-macos-arm64-1.0.3.tgz \
    6a6b67b3f638f015e09c093b67c7609a07101b971a1a6d6a83d1a7f75861a4b2 "$chart_tools/unittest.tgz"
  mkdir -p "$HELM_PLUGINS/unittest"
  tar -xzf "$chart_tools/unittest.tgz" -C "$HELM_PLUGINS/unittest"
)
