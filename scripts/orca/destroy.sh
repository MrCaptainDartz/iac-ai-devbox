#!/usr/bin/env bash
# destroy — one workspace, named by the project root Orca passes (its working directory here), resolved
# against the metadata on the VM. Never "the most recent one": that destroys the neighbour.
set -euo pipefail
. "$(dirname "$0")/_state.sh"
instance="$(resolve_instance "${1:-${DEVBOX_INSTANCE:-$PWD}}")"
helper "destroy $instance"
rm -f "$statedir"/*.json 2>/dev/null || true
