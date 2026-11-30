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

echo "== install admin-mtls (ephemeral Secrets)"
tls_dir="$chart_tools/admin-mtls"
mkdir -p "$tls_dir"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
  -keyout "$tls_dir/ca.key" -out "$tls_dir/ca.crt" -days 1 -subj "/CN=busbar-ci-ca" >/dev/null 2>&1
openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
  -keyout "$tls_dir/tls.key" -out "$tls_dir/server.csr" -subj "/CN=t-admin-mtls-busbar-admin" >/dev/null 2>&1
openssl x509 -req -in "$tls_dir/server.csr" -CA "$tls_dir/ca.crt" -CAkey "$tls_dir/ca.key" \
  -CAcreateserial -out "$tls_dir/tls.crt" -days 1 >/dev/null 2>&1
kubectl create secret tls ci-admin-server-tls --cert="$tls_dir/tls.crt" --key="$tls_dir/tls.key"
kubectl create secret generic ci-admin-client-ca --from-file=ca.crt="$tls_dir/ca.crt"
helm install t-admin-mtls charts/busbar -f charts/busbar/ci/default-values.yaml \
  --set service.admin.enabled=true \
  --set adminTLS.enabled=true \
  --set adminTLS.existingSecret=ci-admin-server-tls \
  --set adminTLS.clientCASecret=ci-admin-client-ca \
  --wait --timeout 18m || {
  status=$?
  kubectl get pods -o wide || true
  kubectl describe pods || true
  kubectl logs -l "app.kubernetes.io/instance=t-admin-mtls" --tail=100 --all-containers || true
  exit "$status"
}
helm test t-admin-mtls --timeout 3m || {
  status=$?
  kubectl get pods -o wide || true
  kubectl describe pods || true
  kubectl logs -l "app.kubernetes.io/instance=t-admin-mtls" --tail=100 --all-containers || true
  exit "$status"
}
helm uninstall t-admin-mtls --wait
kubectl delete secret ci-admin-server-tls ci-admin-client-ca --ignore-not-found
