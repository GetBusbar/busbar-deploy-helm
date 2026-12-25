#!/bin/sh
# Every shipped fixture must lint (strict) and render; with no config the chart must refuse to render, and for the
# config-required reason, not just any failure. Needs Helm and Ruby on PATH.
set -eu
manifest=$(mktemp)
numeric_secret=$(mktemp)
trap 'rm -f "$manifest" "$numeric_secret"' EXIT
cat > "$numeric_secret" <<'YAML'
secrets:
  data:
    ACCOUNT_ID: 123456789012
YAML
for f in charts/busbar/ci/*-values.yaml; do
  helm lint charts/busbar --strict -f "$f"
  helm template t charts/busbar --api-versions cert-manager.io/v1 -f "$f" > "$manifest"
  ruby -ryaml -e '
    document = YAML.load_stream(File.read(ARGV[0])).find do |doc|
      doc.is_a?(Hash) && doc["kind"] == "ConfigMap" && doc.fetch("data", {}).key?("config.yaml")
    end
    abort "#{ARGV[1]}: rendered config.yaml is missing" unless document
    chain = YAML.safe_load(document["data"]["config.yaml"]).dig("auth", "chain")
    unless chain.is_a?(Array) && !chain.empty? && chain.all? { |step| step.is_a?(String) && !step.empty? }
      abort "#{ARGV[1]}: rendered auth.chain must contain at least one provider"
    end
    if File.basename(ARGV[1]) == "admin-mtls-values.yaml"
      docs = YAML.load_stream(File.read(ARGV[0]))
      cfg = YAML.safe_load(document["data"]["config.yaml"])
      abort "#{ARGV[1]}: admin_listen must bind 0.0.0.0:8081" unless cfg["admin_listen"] == "0.0.0.0:8081"
      abort "#{ARGV[1]}: admin_tls.client_ca must be configured" unless cfg.dig("admin_tls", "client_ca", "file") == "/etc/busbar/tls/admin-ca/ca.crt"
      cert = docs.find { |doc| doc.is_a?(Hash) && doc["kind"] == "Certificate" }
      abort "#{ARGV[1]}: cert-manager Certificate resource is missing" unless cert
    end
  ' "$manifest" "$f"
done
if err=$(helm template t charts/busbar 2>&1 >/dev/null); then
  echo "an install with no config must fail the render"; exit 1
fi
printf '%s' "$err" | grep -Fq 'is REQUIRED and is empty' || { echo "no-config render failed for the wrong reason:"; printf '%s\n' "$err"; exit 1; }
if err=$(helm template t charts/busbar -f charts/busbar/ci/governance-values.yaml -f "$numeric_secret" -s templates/secret.yaml 2>&1 >/dev/null); then
  echo "unquoted large numeric secret must fail the render"; exit 1
fi
printf '%s' "$err" | grep -Fq 'secrets.data.ACCOUNT_ID must be quoted as a string' || { echo "numeric secret failed for the wrong reason:"; printf '%s\n' "$err"; exit 1; }
