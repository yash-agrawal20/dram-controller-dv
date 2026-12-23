#!/usr/bin/env bash
# Stage 1 smoke test: Ramulator 2.1's own example config runs and prints statistics.
set -euo pipefail
docker run --rm -w /opt/ramulator2 mc-ramulator2:7bead6c python3 examples/example_config.py 2>&1 | tail -25
