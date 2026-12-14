#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export KUBECTL="$work/kubectl" FIXTURE="$work/resources"
cat > "$KUBECTL" <<'STUB'
#!/usr/bin/env bash
set -eu
[[ $# -eq 8 && $1 == --namespace && $2 == handoff-test && $3 == get &&
   $4 == deployments,statefulsets,pods && $5 == --selector &&
   $6 == app.kubernetes.io/instance=team.prod && $7 == --output && $8 == json ]] || exit 2
if [[ ${KUBECTL_ERROR:-0} == 1 ]]; then
  echo 'forbidden' >&2
  exit 1
fi
cat "$FIXTURE"
STUB
chmod +x "$KUBECTL"
preflight="$root/scripts/handoff-preflight.sh"

expect_blocked() {
  local output
  if output=$("$preflight" handoff-test team.prod 2>&1); then
    echo "expected handoff to fail: $*" >&2
    exit 1
  fi
  for expected in "$@"; do
    [[ $output == *"$expected"* ]] || { printf '%s\n' "$output" >&2; exit 1; }
  done
}

deployment='{"kind":"Deployment","metadata":{"name":"old-deployment"}}'
statefulset='{"kind":"StatefulSet","metadata":{"name":"old-statefulset"}}'
workload_pod() {
  printf '{"kind":"Pod","metadata":{"name":"%s"%s,"labels":{"app.kubernetes.io/instance":"team.prod","app.kubernetes.io/name":"busbar"}},"status":{"phase":"%s"}}' "$1" "$2" "$3"
}
running=$(workload_pod running '' Running)
pending=$(workload_pod pending '' Pending)
terminating=$(workload_pod terminating ',"deletionTimestamp":"2026-01-01T00:00:00Z"' Running)

printf '{"items":[%s]}\n' "$statefulset" > "$FIXTURE"
expect_blocked StatefulSet/old-statefulset
printf '{"items":[%s]}\n' "$deployment" > "$FIXTURE"
expect_blocked Deployment/old-deployment
printf '{"items":[%s,%s,%s]}\n' "$running" "$pending" "$terminating" > "$FIXTURE"
expect_blocked Pod/running Pod/pending Pod/terminating
printf '{"items":[%s,%s,%s]}\n' "$deployment" "$statefulset" "$running" > "$FIXTURE"
expect_blocked Deployment/old-deployment StatefulSet/old-statefulset Pod/running
printf '%s\n' '{"items":[{"kind":"Pod","metadata":{"name":"helm-test","labels":{"app.kubernetes.io/instance":"team.prod"}}}]}' > "$FIXTURE"
"$preflight" handoff-test team.prod
printf '%s\n' '{"items":[]}' > "$FIXTURE"
"$preflight" handoff-test team.prod
KUBECTL_ERROR=1 expect_blocked forbidden 'kubectl could not verify'
printf '%s\n' '{}' > "$FIXTURE"
expect_blocked 'could not read resources'

expect_invalid() {
  local status=0
  KUBECTL=/nonexistent "$preflight" "$@" >/dev/null 2>&1 || status=$?
  [[ $status == 2 ]]
}
expect_invalid
expect_invalid handoff-test team.prod extra
expect_invalid '' team.prod
expect_invalid handoff-test ''
expect_invalid invalid.namespace team.prod
expect_invalid handoff-test team..prod
expect_invalid handoff-test 'bad,selector=x'
