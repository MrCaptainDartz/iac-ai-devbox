#!/bin/bash
# image-build — build the sandbox image on this VM, and only when its inputs changed.
#
# The behaviour wanted is `docker compose up`'s: an image that is rebuilt when the recipe changed,
# reused when it did not. There is no registry and no builder on a laptop in the loop — buildah runs
# here, exports an OCI archive, and msb loads it. The digest of what was built is recorded in a
# manifest, and every workspace records it too, so a verdict can always be tied to the tools that
# produced it.
#
# usage: image-build <mode: auto|always|never> <tag> <sources-dir> <state-dir>
set -euo pipefail

MODE="${1:-auto}"
TAG="${2:-devbox/workspace:1}"
SRC="${3:-/var/lib/devbox/images/workspace/src}"
STATE="${4:-/var/lib/devbox/images/workspace}"
SANDBOX_USER="${SANDBOX_USER:-devbox}"
MSB="${MSB:-/opt/microsandbox/bin/msb}"
MSB_LIBKRUNFW="${MSB_LIBKRUNFW:-/opt/microsandbox/lib/libkrunfw-linux-x86_64.so}"
MANIFEST="${STATE}/manifest.json"
TAR="${STATE}/workspace.tar"
LOCK_FILE="${STATE}/.build.lock"

say() { printf 'image-build: %s\n' "$*" >&2; }

# Serialize concurrent runs (e.g. ansible-playbook vs nightly timer).
mkdir -p "$STATE"
exec 9>"$LOCK_FILE"
flock 9

# The key is the recipe itself: any change to the Dockerfile (a version ARG is in there) or to a
# copied file changes it, and nothing else does.
key="$(cd "$SRC" && sha256sum Dockerfile models.json settings.json devbox-warmup.sh verify-tools.sh virtiofs-xattr-shim.c | sha256sum | awk '{print $1}')"

image_loaded() {
  sudo -u "$SANDBOX_USER" -H env MSB_LIBKRUNFW_PATH="$MSB_LIBKRUNFW" \
    "$MSB" image inspect "$TAG" >/dev/null 2>&1 \
    || sudo -u "$SANDBOX_USER" -H "$MSB" image inspect "$TAG" >/dev/null 2>&1
}

loaded_key=""
[ -r "$MANIFEST" ] && loaded_key="$(jq -r '.key // empty' "$MANIFEST" 2>/dev/null || true)"

case "$MODE" in
  never)
    image_loaded || { say "$TAG is not loaded and the mode is 'never'"; exit 3; }
    say "$TAG is present; nothing to build (mode never)"
    exit 0
    ;;
  auto|always) ;;
  *) say "unknown mode: $MODE"; exit 2 ;;
esac

if [ "$MODE" = auto ] && [ "$loaded_key" = "$key" ] && image_loaded; then
  say "inputs unchanged (${key:0:12}); reusing the loaded image"
  exit 0
fi

say "building $TAG (inputs ${key:0:12})"
cd "$SRC"
build_args=()
[ "$MODE" = always ] && build_args=(--build-arg "PI_REFRESH=$(date -u +%Y%m%dT%H%M%SZ)")
buildah bud --network host --format oci "${build_args[@]}" -t "$TAG" . >&2
rm -f "$TAR"
buildah push "$TAG" "oci-archive:${TAR}" >/dev/null
chmod 0644 "$TAR"

say "loading into microsandbox"
# Reclaim unused prior OCI layers BEFORE loading the new image (prune removes any image with 0 sandboxes).
sudo -u "$SANDBOX_USER" -H "$MSB" image prune --yes >/dev/null 2>&1 || true
sudo -u "$SANDBOX_USER" -H "$MSB" image load -i "$TAR" -t "$TAG" >&2
# No early `exit` in the reader: msb is a Rust binary and aborts on a closed pipe (measured: SIGABRT
# 134, "failed printing to stdout: Broken pipe"). Read everything, then parse.
inspect_out="$(sudo -u "$SANDBOX_USER" -H "$MSB" image inspect "$TAG" 2>/dev/null || true)"
digest="$(printf '%s\n' "$inspect_out" | awk '$1 == "Digest:" { d = $2 } END { print d }')"
[ -n "$digest" ] || { say "loaded, but msb reports no digest"; exit 3; }

mkdir -p "$STATE"
# The versions come from the Dockerfile's ARGs: they are what a verdict depends on, so they are kept
# verbatim next to the digest.
grep -E '^ARG [A-Z_]+_VERSION=' "$SRC/Dockerfile" | sed 's/^ARG //' > "${STATE}/versions.txt" || true
# `latest` resolves at build time, so the ARGs do not say what was installed: ask the image itself.
# The versions a verdict depends on must be readable, not inferred.
resolved="$(buildah from "$TAG" 2>/dev/null || true)"
if [ -n "$resolved" ]; then
  buildah run "$resolved" -- /usr/local/bin/verify-tools --json 2>/dev/null \
    > "${STATE}/resolved.json" || true
  buildah rm "$resolved" >/dev/null 2>&1 || true
fi
# jq wants every option BEFORE the filter: `--rawfile … > file` after the program is parsed as an
# option of the program, jq refuses it, and the manifest silently lost `resolved` (measured).
jq -n --arg key "$key" --arg tag "$TAG" --arg digest "$digest" \
      --arg built "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg mode "$MODE" \
      --rawfile versions "${STATE}/versions.txt" \
      --rawfile resolved "${STATE}/resolved.json" \
      '{key: $key, tag: $tag, digest: $digest, built: $built, mode: $mode,
        versions: ($versions | split("\n") | map(select(length > 0))),
        resolved: ($resolved | try fromjson catch {})}' > "$MANIFEST"

rm -f "$TAR"
buildah rmi --prune >/dev/null 2>&1 || true
say "$TAG ready (${digest})"
