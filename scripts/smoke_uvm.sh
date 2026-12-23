#!/usr/bin/env bash
# smoke_uvm.sh: Stage 1 UVM smoke test (UVM 2020.3.2 + constraints + covergroup on Verilator).
# Usage: scripts/smoke_uvm.sh [DDR4|LPDDR4|HBM2]   (run from the junction)
# Build flags follow the MooresLab bridge flow (-O0: UVM at -O1+ needs more memory than this host has).
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/env.sh" || exit 1
P="${1:-DDR4}"; DEF=(); [[ "$P" != DDR4 ]] && DEF=("+define+MC_PROFILE_$P")
W="$WORK_ROOT/uvm_smoke_$P"; rm -rf "$W"; mkdir -p "$W/src"
cp "$MC_ROOT/rtl/mc_cfg_pkg.sv" "$MC_ROOT"/tb/smoke/*.sv "$W/src/"
printf '`include "uvm_pkg_all_v2020_3_2_nodpi.svh"\n' > "$W/src/uvm_pkg_wrap.sv"
FREE="$(free_commit_gb || echo 0)"; JOBS=1; [[ "${FREE:-0}" -ge 4 ]] && JOBS=2
echo "== uvm smoke $P: verilate ($(date +%T)), free commit ${FREE} GB, -j$JOBS"
path_build
( cd "$W/src" && verilator_bin --cc --exe --main --timing --assert --coverage-user \
    --timescale 1ns/1ps -Wno-fatal -Wno-lint -Wno-style \
    --output-split 20000 --output-split-cfuncs 2000 -CFLAGS -O0 \
    +define+MC_NO_CFG_PRINT "${DEF[@]}" "-I$UVM_HOME" --top-module uvm_smoke_top --Mdir ../obj \
    uvm_pkg_wrap.sv mc_cfg_pkg.sv cfg_smoke.sv uvm_smoke.sv ) > "$W/verilate.log" 2>&1 \
  || { grep -E '%Error' "$W/verilate.log" | head; echo "UVM SMOKE: FAIL (verilate)"; exit 1; }
echo "== compile ($(date +%T))"
make -C "$W/obj" -f Vuvm_smoke_top.mk -j "$JOBS" OPT_FAST=-O0 OPT_SLOW=-O0 OPT_GLOBAL=-O0 \
     PYTHON3=python Vuvm_smoke_top > "$W/make.log" 2>&1 \
  || { grep -E 'error|out of memory' "$W/make.log" | head; echo "UVM SMOKE: FAIL (compile)"; exit 1; }
echo "== run ($(date +%T))"
path_run
( cd "$W" && ./obj/Vuvm_smoke_top.exe +UVM_TESTNAME=smoke_test +verilator+seed+7 +UVM_NO_RELNOTES ) > "$W/run.log" 2>&1
tr -d '\r' < "$W/run.log" > "$W/run.txt"
grep -E "SMOKE|UVM_ERROR :|UVM_FATAL :" "$W/run.txt"
grep -q "MC_SMOKE_RESULT: PASS" "$W/run.txt" && grep -qE '^UVM_ERROR :\s+0$' "$W/run.txt" \
  && { echo "UVM SMOKE: PASS ($P)"; exit 0; } || { echo "UVM SMOKE: FAIL, see $W/run.txt"; exit 1; }
