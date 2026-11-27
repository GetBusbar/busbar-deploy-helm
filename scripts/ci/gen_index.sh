#!/bin/sh
# Regenerates docs/index.yaml, the Helm repository index served by GitHub Pages at
# https://getbusbar.github.io/busbar-deploy-helm/index.yaml (Pages source: branch dev, folder /docs).
# Chart packages stay GitHub release assets (releases/download/busbar-<ver>/busbar-<ver>.tgz).
# Usage: scripts/ci/gen_index.sh <dir of busbar-<ver>.tgz files>   (run at each chart release, then commit docs/index.yaml)
set -eu
dir=${1:?directory holding the released busbar-<version>.tgz files}
base=https://github.com/GetBusbar/busbar-deploy-helm/releases/download
helm repo index "$dir" --url "$base/"
sed -E "s#download//?(busbar-[^/ ]+)\.tgz#download/\1/\1.tgz#" "$dir/index.yaml" > "$(dirname "$0")/../../docs/index.yaml"
