#!/usr/bin/env bash
# run_model_selftest.sh: build (once per profile) and run the DRAM model self-test (Stage 3).
# Usage: scripts/run_model_selftest.sh [DDR4|LPDDR4|HBM2 ...]     (default: all three; run from the junction)
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/env.sh" || exit 1
PROFILES=("$@"); [[ ${#PROFILES[@]} -eq 0 ]] && PROFILES=(DDR4 LPDDR4 HBM2)
cd "$MC_ROOT"
SRC=(rtl/mc_cfg_pkg.sv rtl/mc_pkg.sv tb/model/dram_model.sv tb/sva/dram_timing_checker.sv tb/model/tb_model_selftest.sv)
RC=0
for P in "${PROFILES[@]}"; do
  DEF=(); [[ "$P" != DDR4 ]] && DEF=("+define+MC_PROFILE_$P")
  W="$WORK_ROOT/model_$P"; mkdir -p "$W"
  STAMP="$W/stamp"; NEW=0
  for f in "${SRC[@]}"; do [[ "$f" -nt "$STAMP" ]] && NEW=1; done
  if [[ $NEW -eq 1 || ! -x "$W/obj/Vtb_model_selftest.exe" ]]; then
    ( path_build; verilator_bin --binary --timing --assert -Wno-fatal -Wno-lint -Wno-style -O1 \
        "${DEF[@]}" --top-module tb_model_selftest --Mdir "$W/obj" -j 2 "${SRC[@]}" ) \
        > "$W/build.log" 2>&1 || { grep -E '%Error' "$W/build.log" | head -20; echo "BUILD FAIL ($P)"; RC=1; continue; }
    touch "$STAMP"
  fi
  ( path_run; "$W/obj/Vtb_model_selftest.exe" +verilator+seed+1 2>&1 | tr -d '\r' > "$W/run.log" )
  if grep -q "SELFTEST_RESULT: PASS" "$W/run.log"; then
    echo "$P: $(grep SELFTEST_RESULT "$W/run.log")"
  else
    echo "$P: FAIL"; grep -E "FAIL|%Error" "$W/run.log" | head -40; RC=1
  fi
done
exit $RC
