#!/usr/bin/env bash
# run_lite.sh: build (once per profile) and run the Stage 4 bench (mc_lite + DRAM model).
# Usage: [VARIANT=oldest] scripts/run_lite.sh <DDR4|LPDDR4|HBM2> [plusargs...]     (run from the junction)
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/env.sh" || exit 1
P="${1:-DDR4}"; shift || true
DEF=(); [[ "$P" != DDR4 ]] && DEF=("+define+MC_PROFILE_$P")
TAG="lite_$P"
# VARIANT=oldest: the Stage 9 "oldest first" cap (C02 then fails by design; the starve test's bound still applies)
if [[ "${VARIANT:-}" == oldest ]]; then DEF+=("+define+CAP_OLDEST_FIRST"); TAG="${TAG}_oldest"; fi
W="$WORK_ROOT/$TAG"; mkdir -p "$W"
cd "$MC_ROOT"
mapfile -t FILES < <(grep -vE '^\s*(#|$)' rtl/rtl.f)
mapfile -t SVA < <(grep -vE '^\s*(#|$)' tb/sva/sva.f)
SRC=("${FILES[@]}" "${SVA[@]}" tb/model/dram_model.sv tb/stage4/tb_lite.sv)
STAMP="$W/stamp"; NEW=0
for f in "${SRC[@]}"; do [[ "$f" -nt "$STAMP" ]] && NEW=1; done
if [[ $NEW -eq 1 || ! -x "$W/obj/Vtb_lite.exe" ]]; then
  ( path_build; verilator_bin --binary --timing --assert -Wno-fatal -Wno-lint -Wno-style -O1 \
      "${DEF[@]}" --top-module tb_lite --Mdir "$W/obj" -j 2 "${SRC[@]}" ) \
      > "$W/build.log" 2>&1 || { grep -E '%Error' "$W/build.log" | head -20; echo "BUILD FAIL ($P)"; exit 1; }
  touch "$STAMP"
fi
path_run
TAG="$(printf '%s' "$*" | tr -c 'A-Za-z0-9=' '_')"
LOG="$W/run_${TAG:-default}.log"
SEEDARG=(); for a in "$@"; do [[ "$a" == +SEED=* ]] && SEEDARG=("+verilator+seed+${a#+SEED=}"); done
"$W/obj/Vtb_lite.exe" "${SEEDARG[@]}" "$@" 2>&1 | tr -d '\r' > "$LOG"
grep -E "^TB|DRAM_MODEL|SVA FAIL|SVA_SUMMARY|%Error|Assertion" "$LOG" | head -30
grep -q "TB_RESULT: PASS" "$LOG"
