#!/bin/sh
# chart-install: a kind cluster on the runner's Docker daemon, the chart installed with each shipped fixture,
# `--wait` until the engine pod is Ready, then `helm test`. Linux VM with privileged Docker only (see .gitlab-ci.yml).
set -eu
. "$(dirname "$0")/tools.sh"
fetch_verified https://github.com/kubernetes-sigs/kind/releases/download/v0.30.0/kind-linux-arm64 \
  7ea2de9d2d190022ed4a8a4e3ac0636c8a455e460b9a13ccf19f15d07f4f00eb "$chart_tools/kind"
fetch_verified https://dl.k8s.io/release/v1.34.1/bin/linux/arm64/kubectl \
  420e6110e3ba7ee5a3927b5af868d18df17aae36b720529ffa4e9e945aa95450 "$chart_tools/kubectl"
chmod +x "$chart_tools/kind" "$chart_tools/kubectl"
export PATH="$chart_tools:$PATH"
export KUBECONFIG="$chart_tools/kubeconfig"
cluster="chart-install-$CI_JOB_ID"
cleanup() {
  status=$?
  attempt=1
  until delete_output=$(kind delete cluster --name "$cluster" --kubeconfig "$KUBECONFIG" 2>&1); do
    if [ "$attempt" -eq 3 ]; then
      printf 'chart-install: failed to delete kind cluster %s after %s attempts\n%s\n' \
        "$cluster" "$attempt" "$delete_output" >&2
      [ "$status" -ne 0 ] || status=1
      break
    fi
    attempt=$((attempt + 1))
    sleep 2
  done
  rm -rf "$chart_tools" || { [ "$status" -ne 0 ] || status=1; }
  exit "$status"
}
trap cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
kind create cluster --name "$cluster" --kubeconfig "$KUBECONFIG" --wait 180s
for fixture in default governance mutable; do
  release="t-$fixture"
  echo "== install $fixture"
  helm install "$release" charts/busbar -f "charts/busbar/ci/$fixture-values.yaml" --wait --timeout 18m || {
    status=$?
    kubectl get pods -o wide || true
    kubectl describe pods || true
    kubectl logs -l "app.kubernetes.io/instance=$release" --tail=100 --all-containers || true
    exit "$status"
  }
  helm test "$release" --timeout 3m || {
    status=$?
    kubectl get pods -o wide || true
    kubectl describe pods || true
    kubectl logs -l "app.kubernetes.io/instance=$release" --tail=100 --all-containers || true
    exit "$status"
  }
  helm uninstall "$release" --wait
done
