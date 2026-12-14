#!/usr/bin/env bash
set -euo pipefail

exec "$(dirname "$0")/handoff-operation.sh" rollback "$@"
