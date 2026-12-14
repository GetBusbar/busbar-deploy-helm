#!/usr/bin/env bash
set -euo pipefail

export LC_ALL=C
KUBECTL="${KUBECTL:-kubectl}"
usage() {
  echo "Usage: $0 --kube-context <context> [--kubeconfig <path>] <namespace> <release-name>" >&2
  exit 2
}
[[ ${1:-} == --kube-context && -n ${2:-} && $2 != --* ]] || usage
kube_context=$2
kube_args=(--context "$kube_context")
shift 2
if [[ ${1:-} == --kubeconfig ]]; then
  [[ -n ${2:-} ]] || usage
  kubeconfig=$2
  kube_args+=(--kubeconfig "$kubeconfig")
  shift 2
fi
[[ $# -eq 2 ]] || usage
namespace=$1 release=$2
label='[a-z0-9]([a-z0-9-]*[a-z0-9])?'
if ! [[ ${#namespace} -le 63 && $namespace =~ ^$label$ ]]; then
  echo "handoff preflight: invalid Kubernetes namespace '$namespace' in context '$kube_context'" >&2
  exit 2
fi
if ! [[ ${#release} -le 53 && $release =~ ^$label(\.$label)*$ ]]; then
  echo "handoff preflight: invalid Helm release name '$release' in context '$kube_context'" >&2
  exit 2
fi

request_timeout=${KUBECTL_REQUEST_TIMEOUT:-30s}
[[ $request_timeout =~ ^[1-9][0-9]*[smh]$ ]] || request_timeout=30s
for tool in jq "$KUBECTL"; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "handoff preflight: required tool '$tool' not found on PATH" >&2
    exit 1
  fi
done
if ! resources=$("$KUBECTL" "${kube_args[@]}" --namespace "$namespace" "--request-timeout=$request_timeout" get deployments,statefulsets,pods \
  --selector "app.kubernetes.io/instance=$release" --output json); then
  echo "handoff preflight: kubectl could not verify '$release' in namespace '$namespace' in context '$kube_context'" >&2
  exit 1
fi
if ! live=$(jq -er '
  .items
  | if type != "array" then error("expected a resource list") else . end
  | map(
      if (.metadata.name | type) != "string" then error("expected a resource name")
      elif .kind == "Deployment" or .kind == "StatefulSet" then "\(.kind)/\(.metadata.name)"
      elif .kind == "Pod" then
        select((.metadata.labels // {}) | has("app.kubernetes.io/name"))
        | "Pod/\(.metadata.name)"
      else error("unexpected resource kind") end
    )
  | join("\n")
' <<< "$resources"); then
  echo "handoff preflight: could not read resources for '$release' in namespace '$namespace' in context '$kube_context'" >&2
  exit 1
fi
if [[ -n $live ]]; then
  printf "handoff preflight: '%s' in namespace '%s' in context '%s' still has workload resources:\n%s\n" \
    "$release" "$namespace" "$kube_context" "$live" >&2
  exit 1
fi
printf "handoff preflight: '%s' in namespace '%s' in context '%s' is quiesced\n" \
  "$release" "$namespace" "$kube_context"
