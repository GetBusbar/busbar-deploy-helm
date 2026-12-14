#!/usr/bin/env bash
# Verify that a container image tag is actually PULLABLE before this repo publishes a chart that
# points at it.
#
# WHY THIS EXISTS. A busbar release object and its container image are published separately, so
# there is a window in which the release exists and the image does not. A chart bumped to that
# appVersion inside the window falls back (`tag: ""`) to an image that is not there, and every user
# who installs it gets ImagePullBackOff. Run this before bump-chart: no image, no bump, the chart
# stays where it was, and the next release run retries.
#
# Reads the OCI Distribution API directly (the same bytes `docker pull` reads), never Docker Hub's
# tags/search index, which can lag hours behind a real push.
#
# Usage:   verify-image.sh <repository> <tag> [attempts] [sleep-seconds]
# EXPECTED_PLATFORMS is a comma-separated OS/architecture list (default linux/amd64,linux/arm64).
# Example: verify-image.sh getbusbar/busbar 1.6.0
#
# Self-test (proves this script goes RED as well as GREEN, before its verdict is trusted anywhere):
#          verify-image.sh --selftest
set -euo pipefail

ACCEPT='application/vnd.oci.image.index.v1+json,application/vnd.oci.image.manifest.v1+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.docker.distribution.manifest.v2+json'

export LC_ALL=C
platforms=${EXPECTED_PLATFORMS-linux/amd64,linux/arm64}
if ! [[ "$platforms" =~ ^[a-z0-9]+/[a-z0-9]+(,[a-z0-9]+/[a-z0-9]+)*$ ]]; then
  echo "FAIL: EXPECTED_PLATFORMS must list OS/architecture pairs" >&2
  exit 2
fi
command -v jq >/dev/null || { echo "FAIL: jq is required" >&2; exit 1; }
command -v shasum >/dev/null || { echo "FAIL: shasum is required" >&2; exit 1; }

request() {
  "${CURL:-curl}" --disable --connect-timeout 10 --max-time 30 -sS "$@"
}

verify_config_digest() {
  local digest="$1" config="$2" sum
  sum=$(shasum -a 256 < "$config") && [ "sha256:${sum%% *}" = "$digest" ]
}

# The optional fourth argument is a config digest already fetched for platform detection.
verify_manifest_blobs() {
  local manifest="$1" url="$2" auth="$3" fetched_config="${4:-}"
  local blobs blob_digest sum
  if ! blobs=$(jq -er --arg fetched "$fetched_config" '
    def digest_ok: type == "string" and length == 71 and test("^sha256:[a-f0-9]{64}$");
    select(.schemaVersion == 2 and (.config.digest | digest_ok))
    | select(.layers | type == "array" and length > 0 and all(.[]; .digest | digest_ok))
    | [.config.digest, .layers[].digest] | unique
    | select(length <= 256)
    | map(select(. != $fetched)) | join("\n")
  ' "$manifest"); then
    printf '%s' '200/malformed-manifest'
    return 1
  fi
  [ -n "$blobs" ] || return 0
  while IFS= read -r blob_digest; do
    # pipefail preserves a failed transfer even if shasum reads and hashes bytes.
    if ! sum=$(request --fail --location --max-time 120 -H "@$auth" "$url/blobs/$blob_digest" \
      | shasum -a 256); then
      printf '%s' '200/blob-missing'
      return 1
    fi
    if [ "sha256:${sum%% *}" != "$blob_digest" ]; then
      printf '%s' '200/blob-invalid'
      return 1
    fi
  done <<< "$blobs"
}

# Fetch with the same anonymous pull credentials available to chart users.
manifest_status() (
  local repo="$1" tag="$2" token work status digest children child_status blob_status
  local platform config_digest
  local url="https://registry-1.docker.io/v2/$repo"
  token="$(request --fail \
    "https://auth.docker.io/token?service=registry.docker.io&scope=repository:${repo}:pull" \
    | jq -er '.token | strings | select(test("^[A-Za-z0-9._~+/=-]+$"))')" || return 1
  work="$(mktemp -d)" || return 1
  trap 'rm -rf "$work"' EXIT
  printf 'Authorization: Bearer %s\n' "$token" > "$work/auth" || return 1
  status="$(request -o "$work/manifest" -w '%{http_code}' \
    -H "@$work/auth" -H "Accept: ${ACCEPT}" "$url/manifests/$tag")" || return 1
  if [ "$status" = 200 ]; then
    if jq -e '.manifests | type == "array"' "$work/manifest" >/dev/null; then
      if children=$(jq -er --arg expected "$platforms" '
        select(.schemaVersion == 2)
        | [.manifests[]
           | select(.mediaType == "application/vnd.oci.image.manifest.v1+json"
                    or .mediaType == "application/vnd.docker.distribution.manifest.v2+json")
           | select(.digest | strings | length == 71 and test("^sha256:[a-f0-9]{64}$"))
           | {digest, platform: "\(.platform.os)/\(.platform.architecture)"}] as $actual
        | [($expected | split(",") | unique[]) as $platform
           | first($actual[] | select(.platform == $platform)) // null]
        | select(all(.[]; . != null))
        | .[] | [.platform, .digest] | @tsv
      ' "$work/manifest"); then
        while IFS=$'\t' read -r platform digest; do
          child_status="$(request -o "$work/child_manifest" -w '%{http_code}' \
            -H "@$work/auth" -H "Accept: ${ACCEPT}" "$url/manifests/$digest")" || return 1
          if [ "$child_status" != 200 ]; then
            status="200/child-missing/$child_status"
            break
          fi
          if ! config_digest=$(jq -er 'select(.schemaVersion == 2)
            | .config.digest | strings | select(length == 71 and test("^sha256:[a-f0-9]{64}$"))' "$work/child_manifest"); then
            status=200/malformed-manifest
            break
          fi
          blob_status="$(request --fail --location -o "$work/child_config" -w '%{http_code}' \
            -H "@$work/auth" "$url/blobs/$config_digest")" || blob_status=000
          if [ "$blob_status" != 200 ]; then
            status="200/blob-missing/$blob_status"
            break
          fi
          if ! verify_config_digest "$config_digest" "$work/child_config"; then
            status=200/blob-invalid
            break
          fi
          if ! jq -e --arg expected "$platform" '"\(.os)/\(.architecture)" == $expected' "$work/child_config" >/dev/null; then
            status=200/platform-mismatch
            break
          fi
          if ! blob_status=$(verify_manifest_blobs "$work/child_manifest" "$url" "$work/auth" "$config_digest"); then
            status=$blob_status
            break
          fi
        done <<< "$children"
      else
        status=200/platform-mismatch
      fi
    else
      digest=$(jq -er 'select(.schemaVersion == 2)
        | .config.digest | strings | select(length == 71 and test("^sha256:[a-f0-9]{64}$"))' "$work/manifest") || {
        printf '%s' '200/malformed-manifest'
        return
      }
      # A single manifest carries its platform in the referenced image config.
      blob_status="$(request --fail --location -o "$work/config" -w '%{http_code}' \
        -H "@$work/auth" "$url/blobs/$digest")" || blob_status=000
      if [ "$blob_status" != 200 ]; then
        status="200/blob-missing/$blob_status"
      elif ! verify_config_digest "$digest" "$work/config"; then
        status=200/blob-invalid
      elif ! jq -e --arg expected "$platforms" '
        "\(.os)/\(.architecture)" as $actual
        | $expected | split(",") | all(. == $actual)
      ' "$work/config" >/dev/null; then
        status=200/platform-mismatch
      elif ! blob_status=$(verify_manifest_blobs "$work/manifest" "$url" "$work/auth" "$digest"); then
        status=$blob_status
      fi
    fi
  fi
  printf '%s' "$status"
)

verify() {
  local repo="$1" tag="$2" attempts="${3:-10}" nap="${4:-30}" i status=000
  repo=${repo#docker.io/}
  repo=${repo#index.docker.io/}
  case "$repo" in */*) ;; *) repo="library/$repo" ;; esac
  if ! [[ "$repo" =~ ^[a-z0-9]+([_-][a-z0-9]+)*/[a-z0-9]+([._-][a-z0-9]+)*$ && "$tag" =~ ^[a-zA-Z0-9_][a-zA-Z0-9._-]{0,127}$ ]]; then
    echo "FAIL: expected a Docker Hub repository and a valid image tag" >&2
    return 2
  fi
  if ! [[ "$attempts" =~ ^[1-9][0-9]{0,1}$ ]] || [ "$attempts" -gt 60 ]; then
    echo "FAIL: invalid attempts '${attempts}' (must be an integer 1..60)" >&2
    return 2
  fi
  if ! [[ "$nap" =~ ^(0|[1-9][0-9]{0,2})$ ]] || [ "$nap" -gt 300 ]; then
    echo "FAIL: invalid sleep-seconds '${nap}' (must be an integer 0..300)" >&2
    return 2
  fi
  LAST_STATUS=000
  for (( i = 1; i <= attempts; i++ )); do
    status=000
    if ! status="$(manifest_status "$repo" "$tag")"; then
      status=000
    fi
    LAST_STATUS="$status"
    if [ "$status" = "200" ]; then
      echo "OK: ${repo}:${tag} serves $platforms (HTTP 200, attempt ${i}/${attempts})"
      return 0
    fi
    echo "not yet: ${repo}:${tag} -> HTTP ${status} (attempt ${i}/${attempts})"
    [ "$i" -lt "$attempts" ] && sleep "$nap"
  done
  echo "FAIL: ${repo}:${tag} is NOT pullable after ${attempts} attempt(s); last status HTTP ${status}." >&2
  echo "The registry must serve an image for each expected platform ($platforms)." >&2
  return 1
}

if [ "${1:-}" = "--selftest" ]; then
  # A verifier nobody has watched go RED is not a verifier. Both directions, against the real
  # registry, before any caller trusts a verdict from this file.
  echo "== selftest: a tag that really exists must be accepted =="
  verify getbusbar/busbar latest 3 2 || { echo "SELFTEST FAILED: known-good tag was rejected" >&2; exit 1; }
  echo "== selftest: a tag that cannot exist must be refused (expect FAIL below) =="
  if verify getbusbar/busbar 0.0.0-does-not-exist 2 1; then
    echo "SELFTEST FAILED: a nonexistent tag was accepted. This script would wave through exactly" >&2
    echo "the broken-chart publish it exists to prevent." >&2
    exit 1
  fi
  if [ "$LAST_STATUS" != "404" ]; then
    echo "SELFTEST FAILED: expected HTTP 404 for nonexistent tag, got HTTP ${LAST_STATUS}" >&2
    exit 1
  fi
  echo "== selftest: an unknown repository must be refused (expect FAIL below) =="
  if verify getbusbar/no-such-image-at-all 1.0.0 1 1; then
    echo "SELFTEST FAILED: an unknown repository was accepted." >&2
    exit 1
  fi
  if [ "$LAST_STATUS" != "401" ] && [ "$LAST_STATUS" != "404" ]; then
    echo "SELFTEST FAILED: expected HTTP 401/404 for unknown repository, got HTTP ${LAST_STATUS}" >&2
    exit 1
  fi
  echo
  echo "SELFTEST PASSED: accepts a real tag, refuses a missing tag, refuses a missing repository."
  exit 0
fi

if [ "$#" -lt 2 ]; then
  echo "usage: $0 <repository> <tag> [attempts] [sleep-seconds]  |  $0 --selftest" >&2
  exit 2
fi
verify "$@"
