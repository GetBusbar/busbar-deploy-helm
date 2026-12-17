#!/usr/bin/env bash
set -euo pipefail

operation=${1:-}
script_dir=$(dirname "$0")

usage() {
  local destination='<chart>'
  [[ $operation != rollback ]] || destination='<revision>'
  echo "Usage: handoff-$operation.sh --kube-context <context> [--kubeconfig <path>] [--name <chart-name>] <namespace> <release-name> $destination [extra helm $operation args...]" >&2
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
app_name=
if [[ ${1:-} == --name ]]; then
  [[ -n ${2:-} && $2 != --* ]] || usage
  app_name=$2
  shift 2
fi
[[ $# -ge 3 && -n $3 && $3 != -* ]] || usage
if [[ $operation == rollback && ! $3 =~ ^[1-9][0-9]*$ ]]; then
  usage
fi
namespace=$1 release=$2 destination=$3
shift 3

# Preserve the cluster and namespace checked by preflight and refuse dry runs
# before writing a live Lease.
seen_terminator=0
for arg in "$@"; do
  if [[ $arg == -- ]]; then
    seen_terminator=1
    continue
  fi
  case "$arg" in
    --namespace|--namespace=*|-n*|-i*n*|--kube*)
      echo "handoff $operation: supply the Kubernetes target before the namespace" >&2
      exit 2 ;;
    --dry-run|--dry-run=*)
      if [[ $seen_terminator == 0 ]]; then
        echo "handoff $operation: --dry-run is not supported because handoff acquires a live Lease; run 'helm $operation --dry-run' directly after handoff-preflight.sh" >&2
        exit 2
      fi ;;
  esac
done
if [[ -n ${HELM_KUBEAPISERVER:-} ]]; then
  echo "handoff $operation: select the API server through the kubeconfig context" >&2
  exit 2
fi

export LC_ALL=C
if [[ -n $app_name ]] && ! [[ ${#app_name} -le 63 && $app_name =~ ^[A-Za-z0-9]([-A-Za-z0-9_.]*[A-Za-z0-9])?$ ]]; then
  echo "handoff $operation: invalid chart name '$app_name'" >&2
  exit 2
fi
label='[a-z0-9]([a-z0-9-]*[a-z0-9])?'
if ! [[ ${#namespace} -le 63 && $namespace =~ ^$label$ && ${#release} -le 53 && $release =~ ^$label(\.$label)*$ ]]; then
  echo "handoff $operation: invalid namespace '$namespace' or release name '$release'" >&2
  exit 2
fi

kubectl_bin=${KUBECTL:-kubectl}
helm_bin=${HELM:-helm}
for tool in jq "$kubectl_bin" "$helm_bin"; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "handoff $operation: required tool '$tool' not found on PATH" >&2
    exit 1
  fi
done
request_timeout=${KUBECTL_REQUEST_TIMEOUT:-30s}
[[ $request_timeout =~ ^[1-9][0-9]*[smh]$ ]] || request_timeout=30s
reconcile_attempts=${HANDOFF_RECONCILE_ATTEMPTS:-5}
reconcile_interval=${HANDOFF_RECONCILE_INTERVAL:-1}
if ! [[ $reconcile_attempts =~ ^([1-9]|10)$ && $reconcile_interval =~ ^([0-9]|10)$ ]]; then
  echo "handoff $operation: HANDOFF_RECONCILE_ATTEMPTS must be 1..10 and HANDOFF_RECONCILE_INTERVAL must be 0..10 seconds" >&2
  exit 2
fi
kube_args+=(--namespace "$namespace" "--request-timeout=$request_timeout")
lease="handoff-$release"
holder_id="$operation-$$-$RANDOM-$RANDOM"
acquired=0
reconciled_delete_options=
interrupted=0

handoff_holder_prefix=
chart_supports_handoff_holder() {
  local schema= listing member values arg result prefix=
  local has_schema=0
  local -a chart_flags=()
  handoff_holder_prefix=
  if [[ -d $destination && -f $destination/values.schema.json ]]; then
    schema=$(cat "$destination/values.schema.json") || return 2
    has_schema=1
  elif [[ -f $destination && ( $destination == *.tgz || $destination == *.tar.gz ) ]]; then
    listing=$(tar -tzf "$destination") || return 2
    while IFS= read -r member; do
      if [[ $member == -* ]]; then
        return 2
      fi
      if [[ $member =~ ^(\./)?[^/]+/values\.schema\.json$ ]]; then
        schema=$(tar -xOzf "$destination" -- "$member") || return 2
        has_schema=1
        break
      fi
    done <<< "$listing"
  fi
  if [[ $has_schema == 1 ]]; then
    local supported
    supported=$(jq -rs '
      if length == 1 and (.[0] | type == "object") then
        if (.[0].properties.governance.properties // {} | has("handoffHolder")) then
          "top"
        else
          ([.[0].properties // {} | to_entries[] | select(.value.properties.governance.properties // {} | has("handoffHolder")) | .key][0] // "none")
        end
      else error("expected one chart schema object") end
    ' <<< "$schema") || return 2
    if [[ $supported == top ]]; then
      handoff_holder_prefix=
      return 0
    elif [[ $supported != none ]]; then
      handoff_holder_prefix="${supported}."
      return 0
    fi
    return 1
  fi

  while (( $# )); do
    arg=$1
    shift
    case "${arg%%=*}" in
      --) break ;;
      --devel|--insecure-skip-tls-verify|--plain-http|--pass-credentials|--verify|--prov)
        chart_flags+=("$arg") ;;
      --repo|--version|--ca-file|--cert-file|--key-file|--username|--password|--keyring|--registry-config|--repository-config|--repository-cache)
        chart_flags+=("$arg")
        if [[ $arg != *=* ]]; then
          [[ $# -gt 0 ]] || return 2
          chart_flags+=("$1")
          shift
        fi ;;
    esac
  done
  if ! command -v ruby >/dev/null 2>&1; then
    echo "handoff $operation: required tool 'ruby' not found on PATH (needed to inspect remote chart values)" >&2
    exit 1
  fi
  values=$("$helm_bin" show values "$destination" ${chart_flags[@]+"${chart_flags[@]}"}) || return 2
  result=$(ruby -ryaml -rdate -e '
    doc = YAML.safe_load(STDIN.read, permitted_classes: [Date, Time])
    if doc.is_a?(Hash) && doc["governance"].is_a?(Hash) && doc["governance"].key?("handoffHolder")
      puts "top"
    elsif doc.is_a?(Hash)
      sub = doc.find { |_k, v| v.is_a?(Hash) && v["governance"].is_a?(Hash) && v["governance"].key?("handoffHolder") }
      puts(sub ? "sub:#{sub[0]}" : "none")
    else
      puts "none"
    end
  ' <<< "$values") || return 2
  if [[ $result == top ]]; then
    handoff_holder_prefix=
    return 0
  elif [[ $result == sub:* ]]; then
    handoff_holder_prefix="${result#sub:}."
    return 0
  fi
  return 1
}

if [[ $operation == upgrade ]]; then
  if chart_supports_handoff_holder "$@"; then
    # Helm merges literal values after the other --set variants. Insert them
    # before any `--` option terminator so Helm parses them as flags.
    holder_key="${handoff_holder_prefix}governance.handoffHolder"
    injected=()
    inserted=0
    for arg in "$@"; do
      if [[ $inserted == 0 && $arg == -- ]]; then
        injected+=(--set-literal "$holder_key=$holder_id" --set-string "$holder_key=$holder_id")
        inserted=1
      fi
      injected+=("$arg")
    done
    if [[ $inserted == 0 ]]; then
      injected+=(--set-literal "$holder_key=$holder_id" --set-string "$holder_key=$holder_id")
    fi
    set -- "${injected[@]}"
  elif [[ $? != 1 ]]; then
    echo "handoff upgrade: could not inspect governance.handoffHolder support in chart '$destination'" >&2
    exit 1
  fi
fi

for verb in create get delete; do
  if ! allowed=$("$kubectl_bin" "${kube_args[@]}" auth can-i "$verb" leases.coordination.k8s.io) || [[ $allowed != yes ]]; then
    echo "handoff $operation: grant '$verb' on leases.coordination.k8s.io in namespace '$namespace' (context '${target[1]}') before retrying" >&2
    exit 1
  fi
done

get_lease() {
  "$kubectl_bin" "${kube_args[@]}" get leases.coordination.k8s.io "$lease" -o json
}

lease_delete_options() {
  jq -ce --arg holder "$holder_id" '
    select(.spec.holderIdentity == $holder)
    | .metadata
    | select((.uid // "") != "" and (.resourceVersion // "") != "")
    | {apiVersion: "v1", kind: "DeleteOptions", preconditions: {uid, resourceVersion}}
  '
}

release_lease() {
  local status=$? delete_options cleanup_error=
  trap '' HUP INT TERM
  if [[ $acquired == 1 ]]; then
    # Bind the delete to the exact Lease revision whose holder we checked.
    delete_options=$reconciled_delete_options
    if [[ -z $delete_options ]] && ! delete_options=$(get_lease | lease_delete_options); then
      cleanup_error="could not confirm ownership of"
    elif ! "$kubectl_bin" "${kube_args[@]}" delete --raw \
      "/apis/coordination.k8s.io/v1/namespaces/$namespace/leases/$lease" -f - >/dev/null <<< "$delete_options"; then
      cleanup_error="could not delete"
    fi
    if [[ -n $cleanup_error ]]; then
      echo "handoff $operation: $cleanup_error Lease '$lease' in namespace '$namespace' (context '${target[1]}', holder '$holder_id'). Check the Lease manually and delete it only after confirming its recorded holder has stopped." >&2
      [[ $status != 0 ]] || status=1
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
  for (( attempt=1; attempt<=reconcile_attempts; attempt++ )); do
    if observed_lease=$(get_lease); then
      if reconciled_delete_options=$(lease_delete_options <<< "$observed_lease"); then
        acquired=1
        echo "handoff $operation: Lease create failed for '$namespace/$lease' (holder '$holder_id'); releasing the confirmed Lease before retry" >&2
        exit 1
      fi
      if jq -e --arg holder "$holder_id" '
        .spec.holderIdentity | strings | select(length > 0 and . != $holder)
      ' >/dev/null <<< "$observed_lease"; then
        echo "handoff $operation: could not acquire Lease '$lease' in namespace '$namespace' (context '${target[1]}', holder '$holder_id'); another holder owns it" >&2
        exit 1
      fi
    fi
    if (( attempt < reconcile_attempts )); then
      sleep "$reconcile_interval"
    fi
  done
  echo "handoff $operation: could not confirm ownership of Lease '$namespace/$lease' after $reconcile_attempts attempts (context '${target[1]}', holder '$holder_id'). Inspect the Lease and remove it only after confirming its recorded holder has stopped." >&2
  exit 1
fi
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
if [[ $interrupted != 0 ]]; then
  exit "$interrupted"
fi

preflight_args=("${target[@]}")
if [[ -n $app_name ]]; then
  preflight_args+=(--name "$app_name")
fi
"$script_dir/handoff-preflight.sh" "${preflight_args[@]}" "$namespace" "$release"
"$helm_bin" "$operation" "$release" "$destination" --namespace "$namespace" "${target[@]}" "$@"
