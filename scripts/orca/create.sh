#!/usr/bin/env bash
# Orca calls this with the recipe id's argument (`default` or `internal`) and expects the workspace
# description on stdout. Everything it needs comes from the helper, which already owns the rules:
# port allocation, session key, clone, sandbox, endpoint unit. This script adds only what belongs to
# the Mac: the endpoint key, and the address Orca will dial.
set -euo pipefail

profile="${1:-default}"; shift || true
# The VM is local configuration, not source: it lives in ~/.config/devbox/vm (or DEVBOX_VM), so the
# repository carries no address of anyone's network.
vm="${DEVBOX_VM:-$(cat "${XDG_CONFIG_HOME:-$HOME/.config}/devbox/vm" 2>/dev/null || true)}"
[ -n "$vm" ] || { echo "set DEVBOX_VM=user@host, or write it to ~/.config/devbox/vm" >&2; exit 2; }
forge="${DEVBOX_FORGE:-forgejo}"
# The repository, branch and commit come from the checkout the recipe is running in — that is the
# only thing Orca knows, and asking the operator to repeat it as a variable made the recipe fail on
# a repo nobody had named. The commit must exist on the forge: the relay refuses anything else, and
# that refusal is the boundary, not an accident.
root="$(cd "$(dirname "$0")/../.." && pwd)"
url="$(git -C "$root" remote get-url origin 2>/dev/null || printf '')"
repo="${DEVBOX_REPO:-$(printf '%s' "${url%.git}" | grep -oE '[^/:]+/[^/:]+$' || printf '')}"
[ -n "$repo" ] || { echo "no origin remote to name a repository: set DEVBOX_REPO=<owner>/<name>" >&2; exit 2; }
branch="${DEVBOX_BRANCH:-$(git -C "$root" rev-parse --abbrev-ref HEAD)}"
sha="${DEVBOX_SHA:-$(git -C "$root" rev-parse HEAD)}"
instance="${DEVBOX_INSTANCE:-w$(date +%s)$RANDOM}"

# The network policy is not a mode, it is a list: every target given after the profile becomes one
# `--net-rule allow@<target>` inside the sandbox. `internal` with no target is refused rather than
# widened to "private" — the operator or the recipe must say what it opens.
allow=()
if [ "$profile" = internal ] && [ "$#" -eq 0 ]; then
  # Written down locally (~/.config/devbox/orca-targets), never in the repository: the targets are
  # one site's network, and a repository that hardcodes them is a repository that leaks it.
  local_targets="${XDG_CONFIG_HOME:-$HOME/.config}/devbox/orca-targets"
  [ -r "$local_targets" ] || { echo "internal needs targets: $local_targets, or pass them as arguments" >&2; exit 2; }
  while IFS= read -r line; do
    case "$line" in ''|\#*) continue ;; esac
    allow+=(--allow "$line")
  done < "$local_targets"
fi
for target in "$@"; do allow+=(--allow "$target"); done

# The helper runs as `orca`, because that is the account whose systemd --user owns the endpoint unit
# and whose key authorises it. `ubuntu` keeps the root access that copies that key back.
remote="sudo -u ${vm%%@*} -H env XDG_RUNTIME_DIR=/run/user/\$(id -u ${vm%%@*}) \
  sudo -n -u devbox /usr/local/bin/devbox-workspace create \
  --forge '$forge' --repo '$repo' --branch '$branch' --sha '$sha' --instance '$instance' \
  --profile 'default' ${allow[*]+${allow[*]@Q}}"

out="$(ssh "$vm" "$remote")"
port="$(printf '%s' "$out" | jq -r '.connection.port')"
root="$(printf '%s' "$out" | jq -r '.projectRoot')"

# One key per runtime, not per workspace: msb authorises it once, so this copy is stable across
# workspaces and can live in the user's own directory.
keydir="${XDG_CONFIG_HOME:-$HOME/.config}/devbox"
mkdir -p "$keydir"; chmod 700 "$keydir"
if [ ! -s "$keydir/endpoint_ed25519" ]; then
  ssh "$vm" 'sudo cat /home/orca/.ssh/endpoint_ed25519' > "$keydir/endpoint_ed25519"
  chmod 600 "$keydir/endpoint_ed25519"
fi

# Orca hands nothing back when the workspace is closed — no instance id, only the environment it is
# paired with (measured: `ORCA_ENVIRONMENT` names the environment, not the workspace). So the script
# remembers what it created, keyed by the repository Orca opened. One key, one file, no guessing.
statedir="${XDG_CONFIG_HOME:-$HOME/.config}/devbox/state"
mkdir -p "$statedir"; chmod 700 "$statedir"
repo_root="$(git -C "$(dirname "$0")/../.." rev-parse --show-toplevel)"
state="$statedir/$(printf '%s' "$repo_root" | shasum -a 256 | cut -c1-16).json"
printf '%s' "$out" | jq --arg repo "$repo_root" \
  '{instance: (.projectRoot | split("/") | .[-2]), port: .connection.port,
    projectRoot: .projectRoot, repo: $repo}' > "$state"
chmod 600 "$state"

# Remember what was created: see _state.sh for why this file is the only identifier Orca leaves us.
statedir="${XDG_CONFIG_HOME:-$HOME/.config}/devbox/state"
mkdir -p "$statedir"; chmod 700 "$statedir"
state="$statedir/$(printf '%s' "$(git -C "$root" rev-parse --show-toplevel)" | shasum -a 256 | cut -c1-16).json"
printf '%s' "$out" | jq --arg repo "$(git -C "$root" rev-parse --show-toplevel)" \
  '{instance: (.projectRoot | split("/") | .[-2]), port: .connection.port,
    projectRoot: .projectRoot, repo: $repo}' > "$state"
chmod 600 "$state"

printf '%s' "$out" | jq --arg key "$keydir/endpoint_ed25519" \
  '.connection.identityFile = $key | del(.ssh)'
