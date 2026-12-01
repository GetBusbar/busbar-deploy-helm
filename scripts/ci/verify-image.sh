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
# EXPECTED_PLATFORMS is a comma-separated OS/architecture[/variant] list (default linux/amd64,linux/arm64).
# Layer transfers use VERIFY_IMAGE_BLOB_SPEED_TIME (30 seconds), VERIFY_IMAGE_BLOB_SPEED_LIMIT
# (1024 bytes/sec) and an optional VERIFY_IMAGE_BLOB_MAX_TIME (seconds).
# Example: verify-image.sh getbusbar/busbar 1.6.0
#
# Self-test (proves this script goes RED as well as GREEN, before its verdict is trusted anywhere):
#          verify-image.sh --selftest
set -euo pipefail

ACCEPT='application/vnd.oci.image.index.v1+json,application/vnd.oci.image.manifest.v1+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.docker.distribution.manifest.v2+json'

export LC_ALL=C
blob_speed_time=${VERIFY_IMAGE_BLOB_SPEED_TIME-30}
blob_speed_limit=${VERIFY_IMAGE_BLOB_SPEED_LIMIT-1024}
blob_max_time=${VERIFY_IMAGE_BLOB_MAX_TIME-}
for setting in VERIFY_IMAGE_BLOB_SPEED_TIME VERIFY_IMAGE_BLOB_SPEED_LIMIT VERIFY_IMAGE_BLOB_MAX_TIME; do
  if [[ ${!setting+x} && ! ${!setting} =~ ^[1-9][0-9]*$ ]]; then
    echo "FAIL: $setting must be a positive integer" >&2
    exit 2
  fi
done
platforms=${EXPECTED_PLATFORMS-linux/amd64,linux/arm64}
if ! [[ "$platforms" =~ ^[a-z0-9]+/[a-z0-9]+(/[a-z0-9]+)?(,[a-z0-9]+/[a-z0-9]+(/[a-z0-9]+)?)*$ ]]; then
  echo "FAIL: EXPECTED_PLATFORMS must list OS/architecture[/variant] entries" >&2
  exit 2
fi
command -v jq >/dev/null || { echo "FAIL: jq is required" >&2; exit 1; }
command -v shasum >/dev/null || { echo "FAIL: shasum is required" >&2; exit 1; }
command -v ruby >/dev/null || { echo "FAIL: ruby is required" >&2; exit 1; }

# Index descriptors and image configs must both satisfy the requested platform.
platform_filter='
  def matches_platform($expected):
    ($expected | split("/")) as [$os, $arch, $requested_variant]
    | (if .variant == null then "" else .variant end) as $variant
    | .os == $os and .architecture == $arch
      and (if $requested_variant != null then $variant == $requested_variant
           else $variant == ""
             or ($os == "linux" and $arch == "amd64" and $variant == "v1")
             or ($os == "linux" and $arch == "arm64" and $variant == "v8")
           end);
'

request() {
  "${CURL:-curl}" --disable --connect-timeout 10 --max-time 30 -sS "$@"
}

matches_file_descriptor() {
  local file="$1" digest="$2" size="$3" sum count
  sum=$(shasum -a 256 < "$file") && count=$(wc -c < "$file") &&
    [ "sha256:${sum%% *}" = "$digest" ] && [ "${count//[[:space:]]/}" = "$size" ]
}

layer_format() {
  case "$1" in
    application/vnd.oci.image.layer.v1.tar|application/vnd.docker.image.rootfs.diff.tar)
      printf '%s' tar ;;
    application/vnd.oci.image.layer.v1.tar+gzip|application/vnd.docker.image.rootfs.diff.tar.gzip)
      printf '%s' tar+gzip ;;
    application/vnd.oci.image.layer.v1.tar+zstd)
      printf '%s' tar+zstd ;;
    *)
      return 1 ;;
  esac
}

verify_tar_stream() {
  ruby -e '
    def read_exact(length)
      bytes = STDIN.read(length)
      exit 1 unless bytes && bytes.bytesize == length
      bytes
    end

    def pax_size(payload)
      offset = 0
      size = nil
      while offset < payload.bytesize
        space = payload.index(" ", offset)
        exit 1 unless space && space - offset <= 7
        digits = payload.byteslice(offset, space - offset)
        exit 1 unless digits.match?(/\A[1-9][0-9]*\z/)
        length = digits.to_i
        limit = offset + length
        exit 1 unless length >= digits.bytesize + 3 && limit <= payload.bytesize
        exit 1 unless payload.getbyte(limit - 1) == 10

        record = payload.byteslice(space + 1, limit - space - 2)
        key, separator, value = record.partition("=")
        exit 1 if separator.empty? || key.empty? || key.include?("\0")
        exit 1 unless key.force_encoding(Encoding::UTF_8).valid_encoding?
        if key == "size"
          exit 1 unless value.match?(/\A[0-9]+\z/)
          digits = value.sub(/\A0+/, "")
          exit 1 if digits.bytesize > 19
          size = digits.to_i
          exit 1 if size > (1 << 63) - 1
        end
        offset = limit
      end
      size
    end

    STDIN.binmode
    zero = "\0" * 512
    typeflags = "\00001234567gxLKSDMNV"
    octal = /\A[ ]*([0-7]+)[\x00 ]*\z/
    entries = false
    zero_blocks = 0
    pending_metadata = false
    file_size = nil
    begin
      while (header = STDIN.read(512))
        exit 1 unless header.bytesize == 512
        if header == zero
          exit 1 if pending_metadata
          zero_blocks += 1
          next
        end
        exit 1 unless zero_blocks == 0

        checksum = octal.match(header.byteslice(148, 8))
        exit 1 unless checksum
        header[148, 8] = " " * 8
        unsigned = header.bytes.sum
        signed = header.unpack("c*").sum
        exit 1 unless [unsigned, signed].include?(checksum[1].to_i(8))
        type = header.byteslice(156, 1)
        exit 1 unless typeflags.include?(type)

        size_field = header.byteslice(124, 12)
        if (size_field.getbyte(0) & 0x80) != 0
          # GNU base-256 uses a marker bit followed by a signed integer.
          exit 1 if (size_field.getbyte(0) & 0x40) != 0
          size_field.setbyte(0, size_field.getbyte(0) & 0x7f)
          size = size_field.unpack1("H*").to_i(16)
        else
          size_match = octal.match(size_field)
          exit 1 unless size_match
          size = size_match[1].to_i(8)
        end
        if ["x", "g", "L", "K"].include?(type)
          exit 1 if size > 1_048_576
          payload = read_exact(size)
          read_exact(-size % 512)
          case type
          when "x"
            file_size = pax_size(payload) || file_size
          when "g"
            exit 1 unless pax_size(payload).nil?
          end
          pending_metadata = true unless type == "g"
          entries = true
          next
        end

        size = file_size || size
        remaining = ((size + 511) / 512) * 512
        while remaining > 0
          length = [remaining, 65536].min
          read_exact(length)
          remaining -= length
        end
        file_size = nil
        pending_metadata = false
        entries = true
      end
      exit 1 if pending_metadata
      exit 1 unless entries || zero_blocks >= 2
    ensure
      # Keep the FIFO open until the producer finishes, even for invalid headers.
      IO.copy_stream(STDIN, File::NULL)
    end
  '
}

# Stream the stored bytes once, checking the archive and DiffID on the uncompressed bytes.
verify_layer() {
  local url="$1" work="$2" digest="$3" size="$4" format="$5"
  local transfer_timeout=$blob_max_time
  if [ -z "$transfer_timeout" ]; then
    # Allow about one second per MiB plus setup time, between 10 and 60 minutes.
    transfer_timeout=$(awk -v size="$size" 'BEGIN {
      seconds = size / 1048576 + 120
      printf "%d", (seconds < 600 ? 600 : (seconds > 3600 ? 3600 : seconds))
    }') || return 1
  fi
  local count_pid tar_pid diff_pid= count sum decompressor= invalid=0
  local -a fifos=("$work/layer.fifo" "$work/tar.fifo")
  case "$format" in
    tar+gzip) decompressor=gzip ;;
    tar+zstd) decompressor=zstd ;;
  esac
  if [ -n "$decompressor" ] && ! command -v "$decompressor" >/dev/null; then
    printf '%s' '200/unsupported-layer-compression'
    return 1
  fi

  verify_tar_stream < "$work/tar.fifo" &
  tar_pid=$!
  if [ -n "$decompressor" ]; then
    fifos=("$work/layer.fifo" "$work/diffid.fifo")
    (
      if ! "$decompressor" -dc | tee "$work/tar.fifo" | shasum -a 256 > "$work/layer.diffid"; then
        # Drain the FIFO so invalid compressed bytes do not interrupt the transfer.
        cat >/dev/null
        exit 1
      fi
    ) < "$work/diffid.fifo" &
    diff_pid=$!
  fi
  wc -c < "$work/layer.fifo" > "$work/layer.size" &
  count_pid=$!
  if ! request --fail --location --max-time "$transfer_timeout" \
      --speed-time "$blob_speed_time" --speed-limit "$blob_speed_limit" \
      -H "@$work/auth" "$url/blobs/$digest" \
    | tee "${fifos[@]}" | shasum -a 256 > "$work/layer.sha256"; then
    # If tee failed before opening a FIFO, its reader may still be waiting.
    kill "$count_pid" "$tar_pid" ${diff_pid:+"$diff_pid"} 2>/dev/null || :
    wait "$count_pid" "$tar_pid" 2>/dev/null || :
    if [ -n "$diff_pid" ]; then wait "$diff_pid" 2>/dev/null || :; fi
    printf '%s' '200/blob-missing'
    return 1
  fi
  wait "$count_pid" || invalid=1
  if [ -n "$diff_pid" ]; then wait "$diff_pid" || invalid=1; fi
  wait "$tar_pid" || invalid=1
  if [ "$invalid" = 1 ] || ! read -r count < "$work/layer.size" ||
    ! read -r sum _ < "$work/layer.sha256" ||
    [ "sha256:$sum" != "$digest" ] || [ "$count" != "$size" ]; then
    printf '%s' '200/blob-invalid'
    return 1
  fi
  if [ -n "$diff_pid" ] && ! read -r sum _ < "$work/layer.diffid"; then
    printf '%s' '200/blob-invalid'
    return 1
  fi
  printf 'sha256:%s' "$sum"
}

# Validate descriptors and reject conflicting sizes before downloading blobs.
verify_manifest_blobs() {
  local manifest="$1" url="$2" work="$3" expected="$4"
  local blobs layer_count config_digest config_size digest size status verified_size
  local layers media_type format expected_diff_id cached actual_diff_id
  if ! blobs=$(jq -er '
    def digest_ok: type == "string" and length == 71 and test("^sha256:[a-f0-9]{64}$");
    def size_ok: type == "number" and . == floor and . >= 0;
    def descriptor_ok: (.digest | digest_ok) and (.size | size_ok);
    def pair: [.digest, (.size | floor)];
    select(.schemaVersion == 2 and (.config | descriptor_ok))
    | select(.layers | type == "array" and length > 0
        and all(.[]; descriptor_ok and (.mediaType | type == "string" and length > 0)))
    | [(.config | pair), (.layers[] | pair)] as $pairs
    | ($pairs | unique) as $unique
    | select($unique | length <= 256)
    | if any($unique | group_by(.[0])[]; length > 1) then "conflicting-sizes"
      else (.layers | length), ($pairs[0] | @tsv)
      end
  ' "$manifest"); then
    printf '%s' '200/malformed-manifest'
    return 1
  fi
  if [ "$blobs" = conflicting-sizes ]; then
    printf '%s' '200/blob-invalid'
    return 1
  fi
  {
    read -r layer_count
    IFS=$'\t' read -r config_digest config_size
    verified_size=$(awk -v digest="$config_digest" '$1 == digest { print $2; exit }' "$work/verified_blobs") || return 1
    if [ -n "$verified_size" ] && [ "$verified_size" != "$config_size" ]; then
      printf '%s' '200/blob-invalid'
      return 1
    fi
    status="$(request --fail --location -o "$work/config" -w '%{http_code}' \
      -H "@$work/auth" "$url/blobs/$config_digest")" || status=000
    if [ "$status" != 200 ]; then
      printf '200/blob-missing/%s' "$status"
      return 1
    fi
    if ! matches_file_descriptor "$work/config" "$config_digest" "$config_size"; then
      printf '%s' '200/blob-invalid'
      return 1
    fi
    if ! jq -es --argjson layer_count "$layer_count" '
      select(length == 1) | .[0] | objects | .rootfs | objects
      | .type == "layers"
        and (.diff_ids | type == "array" and length == $layer_count
          and all(.[]; type == "string" and length == 71 and test("^sha256:[a-f0-9]{64}$")))
    ' "$work/config" >/dev/null; then
      printf '%s' '200/config-invalid'
      return 1
    fi
    if ! jq -e --arg expected "$expected" "$platform_filter"'
      . as $config | $expected | split(",")
      | all(.[]; . as $platform | $config | matches_platform($platform))
    ' "$work/config" >/dev/null; then
      printf '%s' '200/platform-mismatch'
      return 1
    fi
    if [ -z "$verified_size" ]; then
      printf '%s\t%s\n' "$config_digest" "$config_size" >> "$work/verified_blobs" || return 1
    fi
    # Keep every occurrence in manifest order, including repeated descriptors.
    if ! layers=$(jq -er --slurpfile config "$work/config" '
      .layers | to_entries[]
      | [.value.digest, (.value.size | floor), .value.mediaType,
         $config[0].rootfs.diff_ids[.key]] | @tsv
    ' "$manifest"); then
      printf '%s' '200/malformed-manifest'
      return 1
    fi
    while IFS=$'\t' read -r digest size media_type expected_diff_id; do
      if ! format=$(layer_format "$media_type"); then
        printf '%s' '200/unsupported-layer-media-type'
        return 1
      fi
      cache_hit=$(awk -v digest="$digest" -v size="$size" '
        $1 == digest {
          if ($2 != size) { print "BAD_SIZE"; exit }
          if (NF == 4) { print "HIT " $3 " " $4; exit }
          print "OK_SIZE"
          exit
        }
      ' "$work/verified_blobs") || return 1
      case "$cache_hit" in
        BAD_SIZE)
          printf '%s' '200/blob-invalid'
          return 1
          ;;
        "HIT "*)
          cached=${cache_hit#HIT }
          if [ "${cached%% *}" != "$format" ]; then
            printf '%s' '200/blob-invalid'
            return 1
          fi
          actual_diff_id=${cached#* }
          ;;
        *)
          cached=""
          if ! actual_diff_id=$(verify_layer "$url" "$work" "$digest" "$size" "$format"); then
            printf '%s' "$actual_diff_id"
            return 1
          fi
          ;;
      esac
      if [ "$actual_diff_id" != "$expected_diff_id" ]; then
        printf '%s' '200/diffid-mismatch'
        return 1
      fi
      if [ -z "$cached" ]; then
        printf '%s\t%s\t%s\t%s\n' "$digest" "$size" "$format" "$actual_diff_id" >> "$work/verified_blobs" || return 1
      fi
    done <<< "$layers"
  } <<< "$blobs"
}

# Fetch with the same anonymous pull credentials available to chart users.
manifest_status() (
  local repo="$1" tag="$2" token work status digest size children child_status blob_status platform
  local url="https://registry-1.docker.io/v2/$repo"
  token="$(request --fail \
    "https://auth.docker.io/token?service=registry.docker.io&scope=repository:${repo}:pull" \
    | jq -er '.token | strings | select(test("^[A-Za-z0-9._~+/=-]+$"))')" || return 1
  work="$(mktemp -d)" || return 1
  trap 'rm -rf "$work"' EXIT
  mkfifo "$work/layer.fifo" "$work/diffid.fifo" "$work/tar.fifo" || return 1
  # Share verified descriptors across child manifests for this attempt.
  : > "$work/verified_blobs" || return 1
  printf 'Authorization: Bearer %s\n' "$token" > "$work/auth" || return 1
  status="$(request -o "$work/manifest" -w '%{http_code}' \
    -H "@$work/auth" -H "Accept: ${ACCEPT}" "$url/manifests/$tag")" || return 1
  if [ "$status" = 200 ] && [[ "$tag" == sha256:* ]]; then
    manifest_actual=$(shasum -a 256 "$work/manifest" | cut -d' ' -f1)
    if [ "sha256:$manifest_actual" != "$tag" ]; then
      status=200/manifest-digest-or-size-mismatch
    fi
  fi
  if [ "$status" = 200 ]; then
    if jq -e '.manifests | type == "array"' "$work/manifest" >/dev/null; then
      if children=$(jq -er --arg expected "$platforms" "$platform_filter"'
        select(.schemaVersion == 2)
        | [.manifests[]
           | select(.mediaType == "application/vnd.oci.image.manifest.v1+json"
                    or .mediaType == "application/vnd.docker.distribution.manifest.v2+json")
           | select(.digest | strings | length == 71 and test("^sha256:[a-f0-9]{64}$"))
          ] as $actual
        | [($expected | split(",") | unique[]) as $platform
           | (first($actual[] | select(.platform | matches_platform($platform))) // null)
           | {expected: $platform, digest, size}]
        | select(all(.[]; .digest != null))
        | .[] | [.expected, .digest, (.size | if type == "number" and . == floor and . >= 0
                      then floor else error("invalid child manifest size") end)] | @tsv
      ' "$work/manifest"); then
        while IFS=$'\t' read -r platform digest size; do
          child_status="$(request -o "$work/child_manifest" -w '%{http_code}' \
            -H "@$work/auth" -H "Accept: ${ACCEPT}" "$url/manifests/$digest")" || return 1
          if [ "$child_status" != 200 ]; then
            status="200/child-missing/$child_status"
            break
          fi
          if ! matches_file_descriptor "$work/child_manifest" "$digest" "$size"; then
            status=200/manifest-digest-or-size-mismatch
            break
          fi
          if ! blob_status=$(verify_manifest_blobs "$work/child_manifest" "$url" "$work" "$platform"); then
            status=$blob_status
            break
          fi
        done <<< "$children"
      else
        status=200/platform-mismatch
      fi
    elif ! blob_status=$(verify_manifest_blobs "$work/manifest" "$url" "$work" "$platforms"); then
      status=$blob_status
    fi
  fi
  printf '%s' "$status"
)

verify() {
  local repo="$1" tag="$2" attempts="${3:-10}" nap="${4:-30}" i status=000
  repo=${repo#docker.io/}
  repo=${repo#index.docker.io/}
  case "$repo" in */*) ;; *) repo="library/$repo" ;; esac
  if ! [[ "$repo" =~ ^[a-z0-9]+([_-][a-z0-9]+)*/[a-z0-9]+([._-][a-z0-9]+)*$ && ( "$tag" =~ ^[a-zA-Z0-9_][a-zA-Z0-9._-]{0,127}$ || "$tag" =~ ^sha256:[a-f0-9]{64}$ ) ]]; then
    echo "FAIL: expected a Docker Hub repository and a valid image tag or sha256 digest" >&2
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

if [[ "${1:-}" == --selftest || "${1:-}" == --self-test ]]; then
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
