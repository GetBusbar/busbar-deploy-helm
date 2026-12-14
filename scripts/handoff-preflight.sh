#!/usr/bin/env bash
set -euo pipefail

export LC_ALL=C
KUBECTL="${KUBECTL:-kubectl}"
if [[ $# -ne 2 ]]; then
  echo "Usage: $0 <namespace> <release-name>" >&2
  exit 2
fi
namespace=$1 release=$2
label='[a-z0-9]([a-z0-9-]*[a-z0-9])?'
if ! [[ ${#namespace} -le 63 && $namespace =~ ^$label$ ]]; then
  echo "handoff preflight: invalid Kubernetes namespace '$namespace'" >&2
  exit 2
fi
if ! [[ ${#release} -le 53 && $release =~ ^$label(\.$label)*$ ]]; then
  echo "handoff preflight: invalid Helm release name '$release'" >&2
  exit 2
fi

if ! resources=$("$KUBECTL" --namespace "$namespace" get deployments,statefulsets,pods \
  --selector "app.kubernetes.io/instance=$release" --output json); then
  echo "handoff preflight: kubectl could not verify '$release' in namespace '$namespace'" >&2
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
  echo "handoff preflight: could not read resources for '$release' in namespace '$namespace'" >&2
  exit 1
fi
if [[ -n $live ]]; then
  printf "handoff preflight: '%s' in namespace '%s' still has workload resources:\n%s\n" \
    "$release" "$namespace" "$live" >&2
  exit 1
fi
printf "handoff preflight: '%s' in namespace '%s' is quiesced\n" "$release" "$namespace"
