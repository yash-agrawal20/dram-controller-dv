#!/usr/bin/env bash
# uvm_build.sh: verilate and compile the UVM testbench for one profile. Every test runs from this binary.
# Usage: scripts/uvm_build.sh <DDR4|LPDDR4|HBM2> [--jobs N]        (run from the junction)
#   BUILD_TAG=name  build into $WORK_ROOT/uvm_<name> instead of uvm_<profile> (mutation: mut_<profile>)
#   RTL_DIR=dir     take the RTL files from dir instead of rtl/ (mutation: the switchable work copy)
#
# Flags follow the MooresLab bridge flow (UVM 2020.3.2 no-DPI on Verilator 5.055, -O0 because UVM at
# -O1+ needs more memory than this host has). Added: --x-assign / --x-initial unique, so that
# +verilator+rand+reset+2 gives every register without a reset a random power-up value (mc_xcheck_test).
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/env.sh" || exit 1
P="${1:-DDR4}"; shift || true
JOBS=""
while [[ $# -gt 0 ]]; do case "$1" in --jobs) JOBS="$2"; shift 2 ;; *) echo "unknown option $1" >&2; exit 2 ;; esac; done
DEF=(); [[ "$P" != DDR4 ]] && DEF=("+define+MC_PROFILE_$P")
W="$WORK_ROOT/uvm_${BUILD_TAG:-$P}"; mkdir -p "$W"
cd "$MC_ROOT"
.venv/Scripts/python.exe scripts/gen_ral.py --check || exit 1
printf '`include "uvm_pkg_all_v2020_3_2_nodpi.svh"\n' > "$W/uvm_pkg_wrap.sv"
mapfile -t RTL < <(grep -vE '^\s*(#|$)' rtl/rtl.f)
if [[ -n "${RTL_DIR:-}" ]]; then RTL=("${RTL[@]/#rtl\//$RTL_DIR/}"); fi
mapfile -t TB  < <(grep -vE '^\s*(//|$)' tb/uvm/uvm.f)
rm -f "$W/obj/Vtb_top.exe"
if [[ -z "$JOBS" ]]; then FREE="$(free_commit_gb || echo 0)"; JOBS=1; [[ "${FREE:-0}" -ge 5 ]] && JOBS=2; fi
echo "== uvm build $P: verilate ($(date +%T)), -j$JOBS"
path_build
verilator_bin --cc --exe --main --timing --assert --coverage-user \
    --x-assign unique --x-initial unique --timescale 1ns/1ps \
    -Wno-fatal -Wno-lint -Wno-style --output-split 20000 --output-split-cfuncs 2000 -CFLAGS -O0 \
    "${DEF[@]}" "-I$UVM_HOME" +incdir+tb/uvm/axi +incdir+tb/uvm/apb +incdir+tb/uvm/env +incdir+tb/uvm/tests \
    --top-module tb_top --Mdir "$W/obj" "$W/uvm_pkg_wrap.sv" "${RTL[@]}" "${TB[@]}" > "$W/verilate.log" 2>&1 \
  || { grep -E '%Error' "$W/verilate.log" | head -30; echo "UVM BUILD: FAIL (verilate, $W/verilate.log)"; exit 1; }
echo "== compile ($(date +%T))"
make -C "$W/obj" -f Vtb_top.mk -j "$JOBS" OPT_FAST=-O0 OPT_SLOW=-O0 OPT_GLOBAL=-O0 PYTHON3=python Vtb_top \
    > "$W/make.log" 2>&1 \
  || { grep -E 'error|out of memory' "$W/make.log" | head -20; echo "UVM BUILD: FAIL (compile, $W/make.log)"; exit 1; }
echo "== UVM BUILD: done $P ($(date +%T)) -> $W/obj/Vtb_top.exe"
