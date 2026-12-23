#!/usr/bin/env bash
# run_basic.sh: build (once per profile) and run the Stage 2 directed bench.
# Usage: scripts/run_basic.sh <DDR4|LPDDR4|HBM2> [plusargs...]     (run from the junction)
#        MODEL=1 scripts/run_basic.sh ...   uses the checking DRAM model (tb/model) instead of the data-only stub
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/env.sh" || exit 1
P="${1:-DDR4}"; shift || true
DEF=(); [[ "$P" != DDR4 ]] && DEF=("+define+MC_PROFILE_$P")
MEM=(tb/stage2/dram_stub.sv); SUF=""
if [[ "${MODEL:-0}" == 1 ]]; then MEM=(tb/model/dram_model.sv); DEF+=("+define+MC_USE_MODEL"); SUF="_model"; fi
W="$WORK_ROOT/basic_$P$SUF"; mkdir -p "$W"
cd "$MC_ROOT"
mapfile -t FILES < <(grep -vE '^\s*(#|$)' rtl/rtl.f)
mapfile -t SVA < <(grep -vE '^\s*(#|$)' tb/sva/sva.f)
FILES+=("${SVA[@]}")
STAMP="$W/stamp"; NEW=0
for f in "${FILES[@]}" tb/stage2/*.sv "${MEM[@]}"; do [[ "$f" -nt "$STAMP" ]] && NEW=1; done
if [[ $NEW -eq 1 || ! -x "$W/obj/Vtb_basic.exe" ]]; then
  ( path_build; verilator_bin --binary --timing --assert -Wno-fatal -Wno-lint -Wno-style -O1 \
      "${DEF[@]}" --top-module tb_basic --Mdir "$W/obj" -j 2 "${FILES[@]}" "${MEM[@]}" tb/stage2/tb_basic.sv ) \
      > "$W/build.log" 2>&1 || { grep -E '%Error' "$W/build.log" | head -20; echo "BUILD FAIL ($P)"; exit 1; }
  touch "$STAMP"
fi
path_run
TAG="$(printf '%s' "$*" | tr -c 'A-Za-z0-9=' '_')"
LOG="$W/run_${TAG:-default}.log"
SEEDARG=(); for a in "$@"; do [[ "$a" == +SEED=* ]] && SEEDARG=("+verilator+seed+${a#+SEED=}"); done
"$W/obj/Vtb_basic.exe" "${SEEDARG[@]}" "$@" 2>&1 | tr -d '\r' > "$LOG"
grep -E "^TB|STUB ERROR|DRAM_MODEL|SVA FAIL|SVA_SUMMARY|%Error|Assertion" "$LOG" | head -30
grep -q "TB_RESULT: PASS" "$LOG"
