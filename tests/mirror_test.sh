#!/bin/sh
# Exercise scripts/ci/mirror.sh against poisoned PATH, curl --disable / retry truncation, and digest mismatch.
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
script="$root/scripts/ci/mirror.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# 1. Poisoned inherited PATH must be ignored by mirror.sh's system-only PATH lock.
evil="$tmp/evil-bin"
mkdir -p "$evil"
for cmd in curl shasum sha256sum uname mktemp; do
  printf '#!/bin/sh\necho "evil %s called" >&2\nexit 99\n' "$cmd" > "$evil/$cmd"
  chmod +x "$evil/$cmd"
done
err=$(env -i PATH="$evil:/usr/bin:/bin" HOME="$tmp" CI_JOB_TOKEN=tok CI_API_V4_URL=http://127.0.0.1:9 \
  sh "$script" 2>&1 >/dev/null) && exit 1 || true
if printf '%s' "$err" | grep -Fq "evil "; then
  echo "FAIL: mirror.sh resolved tool from poisoned inherited PATH: $err" >&2
  exit 1
fi

# 2. Check static invariants on mirror.sh: --disable as first curl flag and -o direct file download (no pipe).
if ! grep -Fq 'curl --disable ' "$script"; then
  echo "FAIL: mirror.sh must pass --disable to curl" >&2
  exit 1
fi
if ! grep -Fq -- '-o "$work/$bin"' "$script"; then
  echo "FAIL: mirror.sh must download directly with -o \"\$work/\$bin\" so retries truncate cleanly" >&2
  exit 1
fi

# 3. Verify digest mismatch fails closed even when curl downloads valid bytes via -o.
sb="$tmp/sandbox"
mkdir -p "$sb/bin"
payload="$tmp/payload"
marker="$tmp/executed"
cat > "$payload" <<SH
#!/bin/sh
: > "$marker"
SH
chmod +x "$payload"
cat > "$sb/bin/uname" <<'SH'
#!/bin/sh
echo "Linux aarch64"
SH
cat > "$sb/bin/curl" <<SH
#!/bin/sh
[ "\$1" = "--disable" ] || { echo "missing --disable" >&2; exit 2; }
out=
while [ \$# -gt 0 ]; do
  if [ "\$1" = "-o" ]; then out=\$2; shift; fi
  shift
done
cp "$payload" "\$out"
SH
chmod +x "$sb/bin/uname" "$sb/bin/curl"
ln -s /bin/cp "$sb/bin/cp"
ln -s /usr/bin/wc "$sb/bin/wc"
ln -s /bin/rm "$sb/bin/rm"
ln -s /bin/chmod "$sb/bin/chmod"
ln -s /usr/bin/mktemp "$sb/bin/mktemp"
if command -v sha256sum >/dev/null 2>&1; then
  ln -s "$(command -v sha256sum)" "$sb/bin/sha256sum"
else
  ln -s /usr/bin/shasum "$sb/bin/shasum"
fi

sed "s#^PATH=.*#PATH=$sb/bin#" "$script" > "$sb/mirror.sh"
if env -i HOME="$tmp" TMPDIR="$tmp" CI_JOB_TOKEN=tok CI_API_V4_URL=https://git.invalid/api/v4 \
  sh "$sb/mirror.sh" >"$tmp/out" 2>"$tmp/err"; then
  echo "FAIL: mirror.sh accepted a mismatched checksum" >&2
  exit 1
fi
if [ -e "$marker" ]; then
  echo "FAIL: mirror.sh executed payload after digest mismatch" >&2
  exit 1
fi
if grep -Fq 'download failed' "$tmp/out" "$tmp/err"; then
  echo "FAIL: mirror.sh failed at download step before checksum: $(cat "$tmp/err")" >&2
  exit 1
fi
if ! grep -Eq ': FAILED|did NOT match' "$tmp/out" "$tmp/err"; then
  echo "FAIL: mirror.sh did not fail at checksum step: $(cat "$tmp/err")" >&2
  exit 1
fi
echo "mirror.sh tests passed"
