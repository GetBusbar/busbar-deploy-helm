#!/usr/bin/env bash
set -euo pipefail

usage() {
  echo "Usage: $0 --kube-context <context> [--kubeconfig <path>] <namespace> <release-name> <revision> [extra helm rollback args...]" >&2
  exit 2
}

[[ ${1:-} == --kube-context && -n ${2:-} && $2 != --* ]] || usage
target=(--kube-context "$2")
shift 2
if [[ ${1:-} == --kubeconfig ]]; then
  [[ -n ${2:-} && $2 != --* ]] || usage
  target+=(--kubeconfig "$2")
  shift 2
fi
[[ $# -ge 3 && $3 =~ ^[1-9][0-9]*$ ]] || usage
namespace=$1 release=$2 revision=$3
shift 3

# Preserve the cluster and namespace checked by preflight.
for arg in "$@"; do
  case "$arg" in
    --namespace|--namespace=*|-n*|--kube*)
      echo "handoff rollback: supply the Kubernetes target before the revision" >&2
      exit 2 ;;
  esac
done
if [[ -n ${HELM_KUBEAPISERVER:-} ]]; then
  echo "handoff rollback: select the API server through the kubeconfig context" >&2
  exit 2
fi

"$(dirname "$0")/handoff-preflight.sh" "${target[@]}" "$namespace" "$release"
exec "${HELM:-helm}" rollback "$release" "$revision" --namespace "$namespace" "${target[@]}" "$@"
