#!/usr/bin/env bash
set -euo pipefail

operation=${1:-}
script_dir=$(dirname "$0")

usage() {
  local destination='<chart>'
  [[ $operation != rollback ]] || destination='<revision>'
  echo "Usage: handoff-$operation.sh --kube-context <context> [--kubeconfig <path>] <namespace> <release-name> $destination [extra helm $operation args...]" >&2
  exit 2
}

[[ $operation == upgrade || $operation == rollback ]] || exit 2
shift
[[ ${1:-} == --kube-context && -n ${2:-} && $2 != --* ]] || usage
target=(--kube-context "$2")
kube_args=(--context "$2")
shift 2
if [[ ${1:-} == --kubeconfig ]]; then
  [[ -n ${2:-} && $2 != --* ]] || usage
  target+=(--kubeconfig "$2")
  kube_args+=(--kubeconfig "$2")
  shift 2
fi
[[ $# -ge 3 && -n $3 && $3 != -* ]] || usage
if [[ $operation == rollback && ! $3 =~ ^[1-9][0-9]*$ ]]; then
  usage
fi
namespace=$1 release=$2 destination=$3
shift 3

# Preserve the cluster and namespace checked by preflight.
for arg in "$@"; do
  case "$arg" in
    --namespace|--namespace=*|-n*|-i*n*|--kube*)
      echo "handoff $operation: supply the Kubernetes target before the namespace" >&2
      exit 2 ;;
  esac
done
if [[ -n ${HELM_KUBEAPISERVER:-} ]]; then
  echo "handoff $operation: select the API server through the kubeconfig context" >&2
  exit 2
fi

export LC_ALL=C
label='[a-z0-9]([a-z0-9-]*[a-z0-9])?'
if ! [[ ${#namespace} -le 63 && $namespace =~ ^$label$ && ${#release} -le 53 && $release =~ ^$label(\.$label)*$ ]]; then
  echo "handoff $operation: invalid namespace '$namespace' or release name '$release'" >&2
  exit 2
fi

kubectl_bin=${KUBECTL:-kubectl}
request_timeout=${KUBECTL_REQUEST_TIMEOUT:-30s}
[[ $request_timeout =~ ^[1-9][0-9]*[smh]$ ]] || request_timeout=30s
kube_args+=(--namespace "$namespace" "--request-timeout=$request_timeout")
lease="handoff-$release"
holder_id="$operation-$$-$RANDOM-$RANDOM"
acquired=0
interrupted=0
release_lease() {
  local status=$?
  trap '' HUP INT TERM
  if [[ $acquired == 1 ]] && ! "$kubectl_bin" "${kube_args[@]}" delete leases.coordination.k8s.io "$lease" >/dev/null; then
    echo "handoff $operation: warning: could not delete Lease '$lease' in namespace '$namespace' (context '${target[1]}', holder '$holder_id')" >&2
  fi
  exit "$status"
}
trap release_lease EXIT
# Record signals during acquisition so a successful create can still be cleaned up.
trap 'interrupted=129' HUP
trap 'interrupted=130' INT
trap 'interrupted=143' TERM
if "$kubectl_bin" "${kube_args[@]}" create -f - >/dev/null <<LEASE
apiVersion: coordination.k8s.io/v1
kind: Lease
metadata:
  name: "$lease"
  namespace: "$namespace"
  annotations:
    busbar.dev/handoff-operation: "$operation"
spec:
  holderIdentity: "$holder_id"
LEASE
then
  acquired=1
else
  echo "handoff $operation: could not acquire Lease '$lease' in namespace '$namespace' (context '${target[1]}', holder '$holder_id')" >&2
  exit 1
fi
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
if [[ $interrupted != 0 ]]; then
  exit "$interrupted"
fi

"$script_dir/handoff-preflight.sh" "${target[@]}" "$namespace" "$release"
"${HELM:-helm}" "$operation" "$release" "$destination" --namespace "$namespace" "${target[@]}" "$@"
