#!/bin/sh
# Scrubbed one-way GitHub mirror via prebuilt busbar-release (pinned SHA256).
set -eu

# Lock PATH to read-only system directories so unprotected jobs on the shared Mac host
# cannot shadow curl, shasum, uname, mktemp, or chmod before verifying busbar-release.
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH

REV="44ea9d8b28a6e4e39e44b2a799de3c05b31055bd"
case "$(uname -sm)" in
  "Darwin arm64")                 target="aarch64-apple-darwin";     sum="79913c926d4dcd0de547aefd7689d5aecc651dfd70eac280ac69c4fc9aad9fa5" ;;
  "Darwin x86_64")                target="x86_64-apple-darwin";      sum="b8dc51f40d1feed1c0211cad31ad66ec34adfa3b1746f1b2594507b038a01b82" ;;
  "Linux aarch64"|"Linux arm64")  target="aarch64-unknown-linux-gnu"; sum="1b59da70c280e3856ea444b3fd37558b6adf0129adc431aff08106e3c26a4103" ;;
  "Linux x86_64")                 target="x86_64-unknown-linux-gnu"; sum="3e60f775516c406e59e2dc548dba020645e27124ae4a40deabd72d23f4ec6e3d" ;;
  *) echo "mirror: unsupported host $(uname -sm)" >&2; exit 1 ;;
esac

work=
cleanup() { if [ -n "$work" ]; then rm -rf "$work"; fi; }
trap cleanup EXIT
trap 'exit 1' INT TERM HUP
work=$(mktemp -d "${TMPDIR:-/tmp}/busbar-mirror-XXXXXX")
chmod 700 "$work"
hdr="$work/job-token.h"

(umask 077; printf 'JOB-TOKEN: %s\n' "$CI_JOB_TOKEN" > "$hdr")
bin="busbar-release-$target"
url="$CI_API_V4_URL/projects/29/packages/generic/busbar-release-tools/$REV/$bin"

MAX_BYTES=104857600
echo "mirror: fetching $bin @ $REV"
if ! curl --disable -fsS -m 300 --proto =https --max-filesize "$MAX_BYTES" \
  --retry 3 --retry-all-errors --retry-delay 2 --retry-max-time 600 \
  -H @"$hdr" -o "$work/$bin" "$url"; then
  echo "mirror: download failed or exceeded $MAX_BYTES bytes" >&2
  exit 1
fi
if ! bytes=$(wc -c < "$work/$bin") || ! [ "$bytes" -le "$MAX_BYTES" ]; then
  echo "mirror: download failed or exceeded $MAX_BYTES bytes" >&2
  exit 1
fi

if command -v sha256sum >/dev/null 2>&1; then
  printf '%s  %s\n' "$sum" "$work/$bin" | sha256sum -c -
else
  printf '%s  %s\n' "$sum" "$work/$bin" | shasum -a 256 -c -
fi

chmod 755 "$work/$bin"
rm -f "$hdr"
if [ "${1:-}" = "rebaseline" ]; then
  "$work/$bin" mirror rebaseline --push
else
  "$work/$bin" mirror
fi
