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
get_lease() {
  "$kubectl_bin" "${kube_args[@]}" get leases.coordination.k8s.io "$lease" -o json
}

release_lease() {
  local status=$? delete_options
  trap '' HUP INT TERM
  if [[ $acquired == 1 ]]; then
    # Bind the delete to the exact Lease revision whose holder we checked.
    if ! delete_options=$(get_lease | jq -ce --arg holder "$holder_id" '
      select(.spec.holderIdentity == $holder)
      | .metadata
      | select((.uid // "") != "" and (.resourceVersion // "") != "")
      | {apiVersion: "v1", kind: "DeleteOptions", preconditions: {uid, resourceVersion}}
    '); then
      echo "handoff $operation: warning: leaving Lease '$lease' in namespace '$namespace' because ownership could not be confirmed (context '${target[1]}', holder '$holder_id')" >&2
    elif ! "$kubectl_bin" "${kube_args[@]}" delete --raw \
      "/apis/coordination.k8s.io/v1/namespaces/$namespace/leases/$lease" -f - >/dev/null <<< "$delete_options"; then
      echo "handoff $operation: warning: could not delete Lease '$lease' in namespace '$namespace' (context '${target[1]}', holder '$holder_id')" >&2
    fi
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
  # The server may have created the Lease before the client lost the response.
  if get_lease | jq -e --arg holder "$holder_id" '.spec.holderIdentity == $holder' >/dev/null; then
    acquired=1
  fi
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
if [[ $operation == upgrade ]]; then
  # Helm merges literal values after the other --set variants, regardless of
  # flag order. Supply the holder last in both groups.
  set -- "$@" --set-literal "governance.handoffHolder=$holder_id" --set-string "governance.handoffHolder=$holder_id"
fi
"${HELM:-helm}" "$operation" "$release" "$destination" --namespace "$namespace" "${target[@]}" "$@"
