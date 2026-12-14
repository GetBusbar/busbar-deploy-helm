#!/usr/bin/env bash
set -euo pipefail

export LC_ALL=C
KUBECTL="${KUBECTL:-kubectl}"
usage() {
  echo "Usage: $0 --kube-context <context> [--kubeconfig <path>] [--name <app-name>] [--chart-name <chart-name>] <namespace> <release-name>" >&2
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
# The chart's app.kubernetes.io/name (busbar.name: nameOverride or the chart name), so
# a sibling subchart in the same release is not mistaken for an outgoing busbar workload.
app_name=busbar
app_name_set=0
chart_name=busbar
explicit_selector=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --name)
      [[ -n ${2:-} ]] || usage
      app_name=$2
      app_name_set=1
      explicit_selector=1
      shift 2
      ;;
    --chart-name)
      [[ -n ${2:-} ]] || usage
      chart_name=$2
      explicit_selector=1
      shift 2
      ;;
    *)
      break
      ;;
  esac
done
if [[ $app_name_set == 0 ]]; then
  app_name=$chart_name
fi
[[ $# -eq 2 ]] || usage
namespace=$1 release=$2
if ! [[ ${#app_name} -le 63 && $app_name =~ ^[A-Za-z0-9]([-A-Za-z0-9_.]*[A-Za-z0-9])?$ ]]; then
  echo "handoff preflight: invalid chart name '$app_name' in context '$kube_context'" >&2
  exit 2
fi
if ! [[ ${#chart_name} -le 63 && $chart_name =~ ^[A-Za-z0-9]([-A-Za-z0-9_.]*[A-Za-z0-9])?$ ]]; then
  echo "handoff preflight: invalid chart name '$chart_name' in context '$kube_context'" >&2
  exit 2
fi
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
if ! live=$(jq -er --arg name "$app_name" --arg chart_name "$chart_name" --argjson explicit_selector "$explicit_selector" '
  .items
  | if type != "array" then error("expected a resource list") else . end
  | ($chart_name | gsub("(?<c>[.^$*+?()\\[\\]{}|\\\\])"; "\\\(.c)")) as $escaped_chart
  | ("^" + $escaped_chart + "-v?(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)([-_].*)?$") as $chart_pattern
  | map(
      (.metadata.labels // {}) as $labels
      | (($labels["helm.sh/chart"] // "") | test($chart_pattern)) as $is_busbar_chart
      | ($labels["busbar.dev/chart"] // "") as $pod_chart
      | ($pod_chart == "" or $pod_chart == $name or $pod_chart == $chart_name) as $matches_chart
      | ($labels["busbar.dev/component"] == "workload" and ($matches_chart | not) and $explicit_selector == 0) as $unrecognized_workload
      | if (.metadata.name | type) != "string" then error("expected a resource name")
      elif .kind == "Deployment" or .kind == "StatefulSet" then
        select($labels["app.kubernetes.io/name"] == $name or $is_busbar_chart)
        | "\(.kind)/\(.metadata.name)"
      elif .kind == "Pod" then
        select(
          $labels["app.kubernetes.io/component"] != "test"
          and (
            $labels["app.kubernetes.io/name"] == $name
            or (
              $labels["busbar.dev/component"] == "workload"
              and ($matches_chart or $explicit_selector == 0)
            )
            or (
              $matches_chart
              and $is_busbar_chart
            )
          )
        )
        | if $unrecognized_workload then
            "Pod/\(.metadata.name) (unrecognized busbar.dev/chart=\($pod_chart); pass --name or --chart-name)"
          else
            "Pod/\(.metadata.name)"
          end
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
