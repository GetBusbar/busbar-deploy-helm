#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export KUBECTL="$work/kubectl" FIXTURE="$work/resources" CURRENT_CONTEXT=idle-cluster
export TARGET_KUBECONFIG="$work/target kubeconfig"
export KUBECTL_CALLS="$work/kubectl-calls"
unset KUBECTL_REQUEST_TIMEOUT
cat > "$KUBECTL" <<'STUB'
#!/usr/bin/env bash
set -eu
printf '%s\n' called >> "$KUBECTL_CALLS"
context=$CURRENT_CONTEXT
if [[ $1 == --context ]]; then
  context=$2
  shift 2
fi
if [[ ${REQUIRE_KUBECONFIG:-0} == 1 ]]; then
  [[ $1 == --kubeconfig && $2 == "$TARGET_KUBECONFIG" ]] || exit 2
  shift 2
fi
[[ $1 == --namespace && $2 == handoff-test && $3 == "--request-timeout=${EXPECTED_REQUEST_TIMEOUT:-30s}" ]] || exit 2
shift 3
[[ $# -eq 6 && $1 == get &&
   $2 == deployments,statefulsets,pods && $3 == --selector &&
   $4 == app.kubernetes.io/instance=team.prod && $5 == --output && $6 == json ]] || exit 2
if [[ ${KUBECTL_ERROR:-0} == 1 ]]; then
  echo 'forbidden' >&2
  exit 1
fi
case "$context" in
  idle-cluster) printf '%s\n' '{"items":[]}' ;;
  target-cluster) cat "$FIXTURE" ;;
  *) exit 2 ;;
esac
STUB
chmod +x "$KUBECTL"
preflight="$root/scripts/handoff-preflight.sh"
target=(--kube-context target-cluster)
preflight_args=("${target[@]}")

expect_blocked() {
  local output
  if output=$("$preflight" "${preflight_args[@]}" handoff-test team.prod 2>&1); then
    echo "expected handoff to fail: $*" >&2
    exit 1
  fi
  for expected in "in context 'target-cluster'" "$@"; do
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
output=$("$preflight" --kube-context "$CURRENT_CONTEXT" handoff-test team.prod)
[[ $output == *"in context '$CURRENT_CONTEXT' is quiesced"* ]]
preflight_args+=(--kubeconfig "$TARGET_KUBECONFIG")
REQUIRE_KUBECONFIG=1 expect_blocked Deployment/old-deployment
preflight_args=("${target[@]}")
printf '{"items":[%s,%s,%s]}\n' "$running" "$pending" "$terminating" > "$FIXTURE"
expect_blocked Pod/running Pod/pending Pod/terminating
printf '{"items":[%s,%s,%s]}\n' "$deployment" "$statefulset" "$running" > "$FIXTURE"
expect_blocked Deployment/old-deployment StatefulSet/old-statefulset Pod/running
printf '%s\n' '{"items":[{"kind":"Pod","metadata":{"name":"helm-test","labels":{"app.kubernetes.io/instance":"team.prod"}}}]}' > "$FIXTURE"
"$preflight" "${target[@]}" handoff-test team.prod
printf '%s\n' '{"items":[]}' > "$FIXTURE"
"$preflight" "${target[@]}" handoff-test team.prod
KUBECTL_REQUEST_TIMEOUT=2m EXPECTED_REQUEST_TIMEOUT=2m "$preflight" "${target[@]}" handoff-test team.prod
KUBECTL_REQUEST_TIMEOUT=0s "$preflight" "${target[@]}" handoff-test team.prod
KUBECTL_ERROR=1 expect_blocked forbidden 'kubectl could not verify'
printf '%s\n' '{}' > "$FIXTURE"
expect_blocked 'could not read resources'

expect_invalid() {
  local status=0
  KUBECTL=/nonexistent "$preflight" "$@" >/dev/null 2>&1 || status=$?
  [[ $status == 2 ]]
}
expect_invalid
expect_invalid handoff-test team.prod
expect_invalid --kube-context '' handoff-test team.prod
expect_invalid "${target[@]}" --kubeconfig '' handoff-test team.prod
expect_invalid "${target[@]}" handoff-test team.prod extra
expect_invalid "${target[@]}" '' team.prod
expect_invalid "${target[@]}" handoff-test ''
expect_invalid "${target[@]}" invalid.namespace team.prod
expect_invalid "${target[@]}" handoff-test team..prod
expect_invalid "${target[@]}" handoff-test 'bad,selector=x'

bash "$root/tools/ci-checks/tests/handoff_operations.sh"
