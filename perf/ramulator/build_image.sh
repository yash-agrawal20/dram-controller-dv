#!/usr/bin/env bash
# Build the Ramulator 2.1 image inside WSL (Docker Engine runs there). Run from Windows with:
#   wsl -d Ubuntu -e bash perf/ramulator/build_image.sh      (cwd = repo junction)
set -euo pipefail
cd "$(dirname "$0")"
docker build -t mc-ramulator2:7bead6c . 2>&1 | tail -20
docker image inspect mc-ramulator2:7bead6c --format 'image {{.Id}} size {{.Size}}'
