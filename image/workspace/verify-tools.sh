#!/bin/bash
# The effect, checked at build time and again inside every live workspace: a binary that answers
# here is a binary an agent can run.
#
# Each check carries its own name, because the command and the name are not the same thing: the
# `git lfs` check is about `git-lfs`, and deriving the name from argv called it `git` (measured).
#
#   verify-tools           human output
#   verify-tools --json    {"git": "...", "git-lfs": "...", ...}
#
# No pipes into `head`: under `pipefail`, the reader closing first turns a working command into a
# 141 and the check lies (measured).
set -uo pipefail

declare -A results=()
rc=0

check() {
  local name="$1"; shift
  local out
  if out="$("$@" 2>&1)"; then
    results["$name"]="${out%%$'\n'*}"
  else
    results["$name"]="FAILED"
    rc=1
  fi
}

check git        git --version
check git-lfs    git lfs version
check ssh        ssh -V
check node       node --version
check npm        npm --version
check pi         pi --version
check python3    python3 --version
check ansible-lint ansible-lint --version
check tofu       tofu version
check tflint     tflint --version
check trivy      trivy --version
check sops       sops --version
check gitleaks   gitleaks version
check ast-grep   sg --version
check docker     docker --version
check jq         jq --version

if [ "${1:-}" = "--json" ]; then
  for name in "${!results[@]}"; do
    printf '%s\t%s\n' "$name" "${results[$name]}"
  done | jq -R -s 'split("\n") | map(select(length > 0) | split("\t") | {(.[0]): (.[1:] | join("\t"))}) | add'
else
  for name in $(printf '%s\n' "${!results[@]}" | sort); do
    if [ "${results[$name]}" = FAILED ]; then
      printf '  FAILED  %-24s\n' "$name" >&2
    else
      printf '  ok      %-24s %s\n' "$name" "${results[$name]}"
    fi
  done
fi

exit "$rc"
