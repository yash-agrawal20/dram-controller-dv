#!/usr/bin/env bash
# run_perf.sh: build (once per profile and variant) and run the Stage 9 trace-replay bench.
# Usage: scripts/run_perf.sh <DDR4|LPDDR4|HBM2> <trace> <outdir> [plusargs...]
#   VARIANT=oldest  builds with +define+CAP_OLDEST_FIRST (the "oldest first" starvation cap, D14)
#   WIDE=1          builds with +define+MC_AXI_WIDE (AXI data bus as wide as the DRAM's bytes per clock)
#   RFD=<n>         read-return credits (default 8; sensitivity runs only)
# Writes <outdir>/run.log, lat.txt (read latencies) and, with CMD=1, cmd.txt (CAS commands on the bus).
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/env.sh" || exit 1
P="$1"; TRACE="$2"; OUT="$3"; shift 3
DEF=(); [[ "$P" != DDR4 ]] && DEF+=("+define+MC_PROFILE_$P")
TAG="perf_$P"
if [[ "${VARIANT:-}" == oldest ]]; then DEF+=("+define+CAP_OLDEST_FIRST"); TAG="${TAG}_oldest"; fi
if [[ "${WIDE:-0}" == 1 ]]; then DEF+=("+define+MC_AXI_WIDE"); TAG="${TAG}_wide"; fi
if [[ -n "${RFD:-}" ]]; then DEF+=("+define+MC_RFD=$RFD"); TAG="${TAG}_rfd$RFD"; fi
W="$WORK_ROOT/$TAG"; mkdir -p "$W"
cd "$MC_ROOT"
mapfile -t FILES < <(grep -vE '^\s*(#|$)' rtl/rtl.f)
SRC=("${FILES[@]}" tb/model/dram_model.sv tb/perf/tb_perf.sv)
STAMP="$W/stamp"; NEW=0
for f in "${SRC[@]}"; do [[ "$f" -nt "$STAMP" ]] && NEW=1; done
if [[ $NEW -eq 1 || ! -x "$W/obj/Vtb_perf.exe" ]]; then
  ( path_build; verilator_bin --binary --timing -Wno-fatal -Wno-lint -Wno-style -O2 \
      "${DEF[@]}" --top-module tb_perf --Mdir "$W/obj" -j 2 "${SRC[@]}" ) \
      > "$W/build.log" 2>&1 || { grep -E '%Error' "$W/build.log" | head -20; echo "BUILD FAIL ($P)"; exit 1; }
  touch "$STAMP"
fi
path_run
mkdir -p "$OUT"
EXTRA=(); [[ "${CMD:-0}" == 1 ]] && EXTRA+=("+CMDFILE=$(cygpath -m "$OUT")/cmd.txt")
"$W/obj/Vtb_perf.exe" "+TRACEFILE=$(cygpath -m "$TRACE")" "+LATFILE=$(cygpath -m "$OUT")/lat.txt" \
  "${EXTRA[@]}" "$@" 2>&1 | tr -d '\r' > "$OUT/run.log"
grep -E "^TB ERROR|^PERF|TB_RESULT|%Error" "$OUT/run.log" | head -8
grep -q "TB_RESULT: PASS" "$OUT/run.log"
