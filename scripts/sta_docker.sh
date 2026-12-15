#!/usr/bin/env bash
# Run OpenSTA (or OpenROAD's built-in STA) from the OpenROAD Docker image, for
# machines without a native `sta` binary. Called by `make sta` as
#   STA_* env vars ... scripts/sta_docker.sh scripts/sta.tcl
# The repository is mounted at the same path inside the container, so every
# absolute path in the STA_* variables stays valid.
#   STA_IMAGE  image to use (default openroad/orfs:latest, linux/amd64)
set -euo pipefail

IMAGE="${STA_IMAGE:-openroad/orfs:latest}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

if ! command -v docker >/dev/null 2>&1; then
  echo "sta_docker: docker not found - install Docker Desktop, or put OpenSTA's 'sta' on PATH" >&2
  exit 1
fi
if ! docker info >/dev/null 2>&1; then
  echo "sta_docker: Docker is installed but not running - start Docker Desktop" >&2
  exit 1
fi

exec docker run --rm --platform linux/amd64 \
  -e STA_LIB -e STA_SRAM_LIB -e STA_NETLIST -e STA_PERIOD -e STA_OUT -e STA_ACT \
  -v "$ROOT:$ROOT" -w "$PWD" "$IMAGE" bash -c '
    for c in sta openroad \
             /OpenROAD-flow-scripts/tools/install/OpenROAD/bin/sta \
             /OpenROAD-flow-scripts/tools/install/OpenROAD/bin/openroad; do
      if command -v "$c" >/dev/null 2>&1; then exec "$c" -exit "$@"; fi
    done
    echo "sta_docker: no sta/openroad binary found in the image" >&2; exit 1' _ "$@"
