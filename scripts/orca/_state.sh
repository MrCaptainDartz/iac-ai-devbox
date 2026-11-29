# Resolving which workspace a call is about.
#
# Orca runs these scripts itself and hands nothing that names the workspace (measured: no instance id
# in the environment; ORCA_ENVIRONMENT names the paired environment). What it does provide is the
# project root from the recipe's own answer — as the working directory, which may be a path that
# exists only on the VM. So the selector is a *string* compared against the metadata the helper
# already keeps, and the local checkout is only a fallback for a human running the script by hand.
# The VM is local configuration, not source: it lives in ~/.config/devbox/vm (or DEVBOX_VM), so the
# repository carries no address of anyone's network.
vm="${DEVBOX_VM:-$(cat "${XDG_CONFIG_HOME:-$HOME/.config}/devbox/vm" 2>/dev/null || true)}"
[ -n "$vm" ] || { echo "set DEVBOX_VM=user@host, or write it to ~/.config/devbox/vm" >&2; exit 2; }
statedir="${XDG_CONFIG_HOME:-$HOME/.config}/devbox/state"

helper() {
  ssh "$vm" "sudo -u ${vm%@*} -H env XDG_RUNTIME_DIR=/run/user/\$(id -u ${vm%@*}) sudo -n -u devbox /usr/local/bin/devbox-workspace $1"
}

resolve_instance() {
  local selector="${1:-}"
  local instance=""
  if [ -n "$selector" ]; then
    instance="$(helper 'ls --json' 2>/dev/null \
      | jq -r --arg r "$selector" '.[] | select(.projectRoot == $r) | .instance' 2>/dev/null | head -1)"
  fi
  if [ -z "$instance" ] && [ -d "$(dirname "$0")/../.." ]; then
    local root; root="$(git -C "$(dirname "$0")/../.." rev-parse --show-toplevel 2>/dev/null || true)"
    if [ -n "$root" ]; then
      local f="$statedir/$(printf '%s' "$root" | shasum -a 256 | cut -c1-16).json"
      instance="$(jq -r '.instance // empty' "$f" 2>/dev/null || true)"
    fi
  fi
  if [ -z "$instance" ]; then
    echo "no workspace matches '$selector'; live workspaces:" >&2
    helper 'ls' >&2 || true
    exit 2
  fi
  printf '%s' "$instance"
}
