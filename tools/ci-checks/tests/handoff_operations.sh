#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/../../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export KUBECTL="$work/kubectl" HELM="$work/mock-helm" HANDOFF_TEST_DIR="$work"
export TARGET_KUBECONFIG="$work/target kubeconfig"
unset KUBECTL_REQUEST_TIMEOUT
cat > "$KUBECTL" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
cd "$HANDOFF_TEST_DIR"
[[ $1 == --context && $2 == target-cluster ]] || exit 2
shift 2
if [[ ${REQUIRE_KUBECONFIG:-0} == 1 ]]; then
  [[ $1 == --kubeconfig && $2 == "$TARGET_KUBECONFIG" ]] || exit 2
  shift 2
fi
[[ $1 == --namespace && $2 == "${EXPECTED_NAMESPACE:-handoff-test}" && $3 == "--request-timeout=${EXPECTED_REQUEST_TIMEOUT:-30s}" ]] || exit 2
shift 3
case "$1" in
  create)
    [[ $# == 3 && $2 == -f && $3 == - ]] || exit 2
    manifest=$(cat)
    ruby -ryaml -e '
      lease = YAML.safe_load(STDIN.read)
      metadata = lease.fetch("metadata")
      namespace = metadata.fetch("namespace")
      operation = ENV.fetch("EXPECTED_OPERATION")
      abort "unexpected Lease" unless
        lease["apiVersion"] == "coordination.k8s.io/v1" && lease["kind"] == "Lease" &&
        metadata["name"] == "handoff-team.prod" &&
        namespace.is_a?(String) && namespace == ENV.fetch("EXPECTED_NAMESPACE", "handoff-test") &&
        metadata.fetch("annotations")["busbar.dev/handoff-operation"] == operation &&
        lease.fetch("spec").fetch("holderIdentity").start_with?("#{operation}-")
    ' <<< "$manifest"
    printf 'create %s\n' "$EXPECTED_OPERATION" >> events
    if ! mkdir lease 2>/dev/null; then
      printf '%s\n' "$manifest" > rejected-lease
      echo 'AlreadyExists' >&2
      exit 1
    fi
    printf '%s\n' "$manifest" > lease/manifest
    ;;
  get)
    [[ $# == 6 && $2 == deployments,statefulsets,pods && $3 == --selector &&
       $4 == app.kubernetes.io/instance=team.prod && $5 == --output && $6 == json &&
       -s lease/manifest ]] || exit 2
    printf 'preflight\n' >> events
    cat resources
    ;;
  delete)
    [[ $# == 3 && $2 == leases.coordination.k8s.io && $3 == handoff-team.prod ]] || exit 2
    printf 'delete\n' >> events
    [[ ${DELETE_ERROR:-0} == 0 ]] || exit 1
    rm lease/manifest
    rmdir lease
    ;;
  *) exit 2 ;;
esac
STUB
cat > "$HELM" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
cd "$HANDOFF_TEST_DIR"
[[ -s lease/manifest ]] || exit 2
printf 'helm %s\n' "$1" >> events
printf '%s\n' "$@" > helm-args
if [[ ${BLOCK_HELM:-0} == 1 ]]; then
  touch helm-started
  for (( i=0; i<250; i++ )); do
    [[ ! -f helm-continue ]] || break
    sleep 0.02
  done
  [[ -f helm-continue && -s lease/manifest ]] || exit 2
fi
exit "${HELM_STATUS:-0}"
STUB
chmod +x "$KUBECTL" "$HELM"
target=(--kube-context target-cluster)
namespace=handoff-test
release=team.prod
chart=./charts/busbar
printf '%s\n' '{"items":[]}' > "$work/resources"

run_handoff() {
  local operation=$1 destination=$2
  shift 2
  EXPECTED_OPERATION=$operation "$root/scripts/handoff-$operation.sh" \
    "${target[@]}" "$namespace" "$release" "$destination" "$@"
}

expect_events() {
  printf '%s\n' "$@" > "$work/expected"
  diff -u "$work/expected" "$work/events"
}

namespace=true EXPECTED_NAMESPACE=true run_handoff rollback 7
expect_events 'create rollback' preflight 'helm rollback' delete

for operation in rollback upgrade; do
  destination=$chart
  [[ $operation != rollback ]] || destination=7
  for with_config in 0 1; do
    rm -f "$work/events"
    target=(--kube-context target-cluster)
    if [[ $with_config == 1 ]]; then
      target+=(--kubeconfig "$TARGET_KUBECONFIG")
      KUBECTL_REQUEST_TIMEOUT=45s EXPECTED_REQUEST_TIMEOUT=45s REQUIRE_KUBECONFIG=1 \
        run_handoff "$operation" "$destination" --wait --timeout 2m
    else
      run_handoff "$operation" "$destination" --wait --timeout 2m
    fi
    expect_events "create $operation" preflight "helm $operation" delete
    [[ ! -e $work/lease ]]
    printf '%s\n' "$operation" "$release" "$destination" --namespace "$namespace" \
      "${target[@]}" --wait --timeout 2m > "$work/expected"
    diff -u "$work/expected" "$work/helm-args"
  done

  target=(--kube-context target-cluster)
  rm -f "$work/events" "$work/helm-args"
  printf '%s\n' '{"items":[{"kind":"Pod","metadata":{"name":"terminating","labels":{"app.kubernetes.io/name":"busbar"}}}]}' > "$work/resources"
  status=0
  output=$(run_handoff "$operation" "$destination" 2>&1) || status=$?
  [[ $status == 1 && $output == *Pod/terminating* && ! -e $work/helm-args && ! -e $work/lease ]]
  expect_events "create $operation" preflight delete
  printf '%s\n' '{"items":[]}' > "$work/resources"

  rm -f "$work/events"
  status=0
  HELM_STATUS=19 run_handoff "$operation" "$destination" || status=$?
  [[ $status == 19 && ! -e $work/lease ]]
  expect_events "create $operation" preflight "helm $operation" delete

  rm -f "$work/events"
  status=0
  output=$(HELM_STATUS=19 DELETE_ERROR=1 run_handoff "$operation" "$destination" 2>&1) || status=$?
  holder_id=$(sed -n 's/^  holderIdentity: "\(.*\)"$/\1/p' "$work/lease/manifest")
  [[ $status == 19 && -n $holder_id &&
     $output == *"warning: could not delete Lease 'handoff-team.prod'"*"holder '$holder_id'"* ]]
  expect_events "create $operation" preflight "helm $operation" delete
  rm -r "$work/lease"
done

# Keep rollback in Helm while upgrade attempts the same atomic create.
rm -f "$work/events"
BLOCK_HELM=1 EXPECTED_OPERATION=rollback "$root/scripts/handoff-rollback.sh" \
  "${target[@]}" "$namespace" "$release" 7 &
first=$!
for (( i=0; i<250; i++ )); do
  [[ ! -f $work/helm-started ]] || break
  sleep 0.02
done
[[ -f $work/helm-started ]]
cp "$work/lease/manifest" "$work/first-lease"
status=0
output=$(run_handoff upgrade "$chart" 2>&1) || status=$?
holder_id=$(sed -n 's/^  holderIdentity: "\(.*\)"$/\1/p' "$work/rejected-lease")
[[ $status == 1 && -n $holder_id && $output == *AlreadyExists* &&
   $output == *'could not acquire Lease'*"holder '$holder_id'"* ]]
expect_events 'create rollback' preflight 'helm rollback' 'create upgrade'
cmp "$work/first-lease" "$work/lease/manifest"
kill -TERM "$first"
touch "$work/helm-continue"
status=0
wait "$first" || status=$?
[[ $status == 143 && ! -e $work/lease ]]
expect_events 'create rollback' preflight 'helm rollback' 'create upgrade' delete

rm -f "$work/events"
expect_invalid() {
  local status=0
  run_handoff "$@" >/dev/null 2>&1 || status=$?
  [[ $status == 2 && ! -e $work/events ]]
}
for operation in rollback upgrade; do
  destination=$chart
  [[ $operation != rollback ]] || destination=7
  for flag in --namespace --namespace=other -n -nother -inother --kube-context --kubeconfig=other --kube-token=token; do
    expect_invalid "$operation" "$destination" "$flag" other
  done
  HELM_KUBEAPISERVER=https://elsewhere.invalid expect_invalid "$operation" "$destination"
done
for revision in 0 abc --flag; do
  expect_invalid rollback "$revision"
done
namespace=invalid.namespace expect_invalid rollback 7
release=team..prod expect_invalid rollback 7
echo "Handoff operation tests passed"
