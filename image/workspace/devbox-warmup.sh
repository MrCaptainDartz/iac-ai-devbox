#!/bin/bash
# Start what a workspace expects to find already running. Idempotent, quiet on success.
# There is no systemd here (PID 1 is msb's own init), so nothing starts the daemon for us.
set -uo pipefail
if [ -S /var/run/docker.sock ] && docker info >/dev/null 2>&1; then exit 0; fi
mkdir -p /var/log
nohup dockerd --host=unix:///var/run/docker.sock >/var/log/dockerd.log 2>&1 &
for _ in $(seq 1 30); do
  docker info >/dev/null 2>&1 && exit 0
  sleep 0.5
done
echo "devbox-warmup: dockerd did not come up; see /var/log/dockerd.log" >&2
exit 0
