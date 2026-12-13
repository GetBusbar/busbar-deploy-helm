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
cluster="chart-install-$CI_JOB_ID"
cleanup() { kind delete cluster --name "$cluster" >/dev/null 2>&1 || true; rm -r "$chart_tools"; }
trap cleanup EXIT
kind create cluster --name "$cluster" --wait 180s
for fixture in default governance mutable; do
  release="t-$fixture"
  echo "== install $fixture"
  if ! helm install "$release" charts/busbar -f "charts/busbar/ci/$fixture-values.yaml" --wait --timeout 18m; then
    kubectl get pods -o wide || true
    kubectl describe pods || true
    kubectl logs -l "app.kubernetes.io/instance=$release" --tail=100 --all-containers || true
    exit 1
  fi
  helm test "$release" --timeout 3m || { kubectl logs "$release-busbar-test-connection" || true; exit 1; }
  helm uninstall "$release" --wait
done
