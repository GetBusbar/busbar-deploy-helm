#!/bin/sh
# Every shipped fixture must lint (strict) and render; with no config the chart must refuse to render, and for the
# config-required reason, not just any failure. Needs helm on PATH (scripts/ci/tools.sh).
set -eu
for f in charts/busbar/ci/*-values.yaml; do
  helm lint charts/busbar --strict -f "$f"
  helm template t charts/busbar --api-versions cert-manager.io/v1 -f "$f" >/dev/null
done
# dataTLS.acceptPlaintext gets past the plaintext-listener guard so the config-required guard is what fires.
if err=$(helm template t charts/busbar --set dataTLS.acceptPlaintext=true 2>&1 >/dev/null); then
  echo "an install with no config must fail the render"; exit 1
fi
printf '%s' "$err" | grep -Fq 'is REQUIRED and is empty' || { echo "no-config render failed for the wrong reason:"; printf '%s\n' "$err"; exit 1; }
