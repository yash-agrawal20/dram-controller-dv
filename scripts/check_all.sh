#!/usr/bin/env bash
# check_all.sh: every verification gate of the project, in order, with one PASS/FAIL line per step.
#
# Usage: scripts/check_all.sh [quick|full]
#   quick (default, about 1.5 h): generated files, smoke, lint, DRAM model self-test, SVA negative control,
#                                 Stage 2 and Stage 4 sweeps, formal proofs
#   full  (about 4.5 h more):     quick + the three UVM builds, the UVM regression and the coverage report
# Mutation testing (mutants/mutants.py, about 70 min) and the performance study (perf/run_study.py, about
# 90 min) are separate; see README.md.
#
# Runs from wherever MC_ROOT points (the junction by default; a fresh clone works the same way, with
# MC_ROOT and WORK_ROOT exported). One heavy job at a time: the host this was built on has 7.4 GB RAM.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
source scripts/env.sh || exit 1
cd "$MC_ROOT"
LEVEL="${1:-quick}"
PY="$MC_ROOT/.venv/Scripts/python.exe"
LOG="$WORK_ROOT/check_all"; mkdir -p "$LOG"
rc=0
step() {  # step <name> <command...>: run, log to $LOG/<name>.log, print one line
  local name="$1"; shift
  local t0=$SECONDS
  if "$@" > "$LOG/$name.log" 2>&1; then
    printf 'PASS  %-16s %5d s\n' "$name" $((SECONDS - t0))
  else
    printf 'FAIL  %-16s %5d s   (%s)\n' "$name" $((SECONDS - t0)) "$LOG/$name.log"; rc=1
  fi
}
gen_check() {  # regenerating from cfg/*.yaml must reproduce the committed files exactly
  "$PY" scripts/gen_cfg.py && git diff --exit-code -- rtl/mc_cfg_pkg.sv cfg docs/timing_table.md
}

step gen_cfg      gen_check
step smoke        bash scripts/smoke.sh
step lint         bash scripts/lint.sh
step model_self   bash scripts/run_model_selftest.sh
step sva_neg      bash scripts/run_sva_neg.sh
step sweep_stub   bash scripts/sweep_basic.sh
step sweep_model  env MODEL=1 bash scripts/sweep_basic.sh
step sweep_lite   bash scripts/sweep_lite.sh
step formal       bash scripts/formal.sh prove kind_t kind_r kind_w kind_q kind_c kind_s
if [[ $LEVEL == full ]]; then
  for P in DDR4 LPDDR4 HBM2; do step "uvm_build_$P" bash scripts/uvm_build.sh "$P"; done
  step uvm_regress  "$PY" scripts/uvm_regress.py --jobs 2
  step coverage     "$PY" scripts/cov_report.py
fi
[[ $rc -eq 0 ]] && echo "CHECK_ALL ($LEVEL): PASS" || echo "CHECK_ALL ($LEVEL): FAIL"
exit $rc
