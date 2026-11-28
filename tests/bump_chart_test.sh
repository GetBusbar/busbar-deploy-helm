#!/bin/sh
# Tests for scripts/ci/bump_chart.py (comparator, validation, appVersion/version bump, error paths).
# Run: sh tests/bump_chart_test.sh
set -u
root=$(cd "$(dirname "$0")/.." && pwd)
bump=$root/scripts/ci/bump_chart.py
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fails=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fails=$((fails + 1)); }
b() { python3 "$bump" "$@"; }

# rc <name> <expected status> <args...>
rc() { name=$1 want=$2; shift 2; b "$@" >/dev/null 2>&1; got=$?; if [ "$got" -eq "$want" ]; then ok "$name"; else bad "$name (status $got, want $want)"; fi; }
# eq <name> <got> <want>
eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got '$2', want '$3')"; fi; }
# contains <name> <haystack> <needle>
contains() { case $2 in *"$3"*) ok "$1";; *) bad "$1 (missing '$3')";; esac; }

# runfile <content> <candidate>: sets status, after, err
runfile() {
  printf '%s' "$1" > "$tmp/Chart.yaml"
  err=$(b "$tmp/Chart.yaml" "$2" 2>&1 >/dev/null); status=$?
  after=$(cat "$tmp/Chart.yaml"; echo x); after=${after%x}
}

# --- comparator and validation
rc "newer: rc -> final"            0 --is-newer 1.6.0-rc.1 1.6.0
rc "not newer: final -> rc"        1 --is-newer 1.6.0 1.6.0-rc.1
rc "not newer: equal"              1 --is-newer 1.6.0 1.6.0
rc "not newer: metadata ignored"   1 --is-newer 1.6.0+one 1.6.0+two
rc "not newer: equal rc"           1 --is-newer 1.6.0-rc.1 1.6.0-rc.1
rc "validate ok"                   0 --validate 1.6.0
rc "validate rejects newline"      2 --validate "$(printf '1.6.0\nact=yes')"
rc "malformed candidate v-prefix"  2 --is-newer 1.6.0 v1.7.0
rc "malformed current v-prefix"    2 --is-newer v1.6.0 1.7.0

# SemVer 2.0.0 section 11.4 precedence
prev=
for v in 1.0.0-1 1.0.0-alpha 1.0.0-alpha.1 1.0.0-alpha.beta 1.0.0-beta 1.0.0-beta.2 1.0.0-beta.11 1.0.0-rc 1.0.0-rc.1 1.0.0; do
  if [ -n "$prev" ]; then
    rc "precedence $prev < $v" 0 --is-newer "$prev" "$v"
    rc "precedence $v > $prev" 1 --is-newer "$v" "$prev"
  fi
  prev=$v
done

# --- bump
runfile 'version: 0.3.0
appVersion: "1.6.0-rc.1"
' 1.6.0
eq "release advances: status" "$status" 0
contains "release advances: appVersion" "$after" 'appVersion: "1.6.0"'
contains "release advances: patch" "$after" 'version: 0.3.1'

runfile 'version: 0.3.0
appVersion: "1.6.0-rc.9"
' 1.6.0-rc.10
eq "rc numbers numeric: status" "$status" 0
contains "rc numbers numeric: appVersion" "$after" 'appVersion: "1.6.0-rc.10"'

for pair in "1.6.0 1.6.0-rc.1" "1.6.0+one 1.6.0+two" "1.6.1 1.6.0"; do
  set -- $pair
  before="version: 0.3.0
appVersion: \"$1\"
"
  runfile "$before" "$2"
  eq "no-op status $1 -> $2" "$status" 0
  eq "no-op file $1 -> $2" "$after" "$before"
done

runfile 'version: 0.3.1
appVersion: "1.6.0"
annotations:
  artifacthub.io/images: |
    - name: busbar
      image: getbusbar/busbar:1.6.0
' 1.6.1
eq "artifacthub rewritten: status" "$status" 0
contains "artifacthub rewritten: image" "$after" 'image: getbusbar/busbar:1.6.1
'
eq "artifacthub rewritten: silent" "$err" ""

runfile 'version: 0.3.0
appVersion: "1.6.0"
' 1.6.1
eq "artifacthub missing: status" "$status" 0
contains "artifacthub missing: appVersion" "$after" 'appVersion: "1.6.1"'
contains "artifacthub missing: warning" "$err" 'artifacthub.io/images'

for cand in 1.7.0garbage "$(printf '1.7.0\nmalicious: true')" 01.7.0 1.7.0-01; do
  before='version: 0.3.0
appVersion: "1.6.0"
'
  runfile "$before" "$cand"
  [ "$status" -ne 0 ] && ok "malformed refused: $(printf %s "$cand" | head -n 1)" || bad "malformed refused: $cand"
  eq "malformed not written: $(printf %s "$cand" | head -n 1)" "$after" "$before"
done

# --- error paths
b >"$tmp/o" 2>"$tmp/e"; eq "no args: status" $? 2
contains "no args: usage" "$(cat "$tmp/e")" 'usage: bump_chart.py'
b a b c d >"$tmp/o" 2>"$tmp/e"; eq "4 args: status" $? 2
contains "4 args: usage" "$(cat "$tmp/e")" 'usage: bump_chart.py'
b --is-newer 1.0.0 >"$tmp/o" 2>"$tmp/e"; eq "--is-newer one arg: status" $? 2
contains "--is-newer one arg: usage" "$(cat "$tmp/e")" 'usage: bump_chart.py'

nines=$(head -c 5000 /dev/zero | tr '\0' 9)
for args in "--is-newer 1.6.0 1.6.$nines" "--validate 1.6.$nines" "--validate 1.6.0-$nines"; do
  err=$(b $args 2>&1 >/dev/null); st=$?
  eq "oversized numeric: status" "$st" 2
  case $err in *Traceback*) bad "oversized numeric: no traceback";; *) ok "oversized numeric: no traceback";; esac
done

rc "1.9.0 < 1.10.0"        0 --is-newer 1.9.0 1.10.0
rc "1.10.0 !< 1.9.0"       1 --is-newer 1.10.0 1.9.0
rc "9.0.0 < 10.0.0"        0 --is-newer 9.0.0 10.0.0
rc "rc.9 < rc.10"          0 --is-newer 1.6.0-rc.9 1.6.0-rc.10

before='appVersion: "1.6.0"
'
runfile "$before" 1.7.0
[ "$status" -ne 0 ] && ok "missing version: refused" || bad "missing version: refused"
contains "missing version: message" "$err" "could not find a semver 'version:' line"
eq "missing version: not written" "$after" "$before"

before='version: 0.3.0
appVersion: 1.6.0
'
runfile "$before" 1.7.0
[ "$status" -ne 0 ] && ok "unquoted appVersion: refused" || bad "unquoted appVersion: refused"
contains "unquoted appVersion: message" "$err" "could not find an 'appVersion:' line"
eq "unquoted appVersion: not written" "$after" "$before"

runfile 'apiVersion: v2
version: 1.2.9
appVersion: "1.6.0"
dependencies:
  - name: x
    version: 9.9.9
' 1.7.0
eq "top-level only: status" "$status" 0
contains "top-level only: bumped" "$after" '
version: 1.2.10
'
contains "top-level only: dependency kept" "$after" '    version: 9.9.9
'
contains "top-level only: apiVersion kept" "$after" 'apiVersion: v2
'

[ $fails -eq 0 ] || { echo "$fails failure(s)"; exit 1; }
echo "all passed"
