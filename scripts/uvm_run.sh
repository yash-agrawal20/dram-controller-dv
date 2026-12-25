#!/usr/bin/env bash
# uvm_run.sh: run one UVM test from the built binary and decide pass/fail strictly (bridge rules).
# Usage: scripts/uvm_run.sh <DDR4|LPDDR4|HBM2> <test> [seed] [plusargs...]
#
# PASS only if: exit status 0; the UVM report summary was printed; UVM_ERROR = 0 and UVM_FATAL = 0; no
# Verilator runtime error (%Error); the test printed "MC_TB_RESULT: PASS". The log, the coverage database
# (.dat) and the performance CSV go to $WORK_ROOT/uvm_<P>/logs.
#   BUILD_TAG=name    run $WORK_ROOT/uvm_<name> (see uvm_build.sh); RUN_TIMEOUT=s wall-clock limit (default 3600)
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/env.sh" || exit 1
[[ $# -ge 2 ]] || { echo "usage: uvm_run.sh <profile> <test> [seed] [plusargs...]" >&2; exit 2; }
P="$1"; TEST="$2"; shift 2
SEED=1; if [[ $# -gt 0 && "$1" =~ ^[0-9]+$ ]]; then SEED="$1"; shift; fi
W="$WORK_ROOT/uvm_${BUILD_TAG:-$P}"; BIN="$W/obj/Vtb_top.exe"
[[ -x "$BIN" ]] || { echo "uvm_run.sh: $BIN missing; run scripts/uvm_build.sh $P" >&2; exit 2; }
LOGDIR="$W/logs"; mkdir -p "$LOGDIR"
SUF=""; for a in "$@"; do SUF+="_$(printf '%s' "${a#+}" | tr -c 'A-Za-z0-9' '-')"; done
NAME="${TEST}${SUF}_s${SEED}"
LOG="$LOGDIR/$NAME.log"
rm -f "$LOGDIR/$NAME.dat"
path_run
( cd "$LOGDIR" && timeout "${RUN_TIMEOUT:-3600}" "$BIN" +UVM_TESTNAME="$TEST" +verilator+seed+"$SEED" +UVM_NO_RELNOTES \
    +verilator+error+limit+1000000 +verilator+coverage+file+"$NAME.dat" +PERF_CSV="$NAME.csv" "$@" ) > "$LOG" 2>&1
RC=$?
tr -d '\r' < "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"
why=()
[[ $RC -eq 0 ]]                                || why+=("exit=$RC")
grep -q 'UVM Report Summary' "$LOG"            || why+=("no-report-summary")
grep -qE '^UVM_ERROR :\s+0$' "$LOG"            || why+=("uvm_error")
grep -qE '^UVM_FATAL :\s+0$' "$LOG"            || why+=("uvm_fatal")
! grep -qE '^(\[[0-9]+\] )?%Error' "$LOG"      || why+=("verilator-error")
grep -q 'MC_TB_RESULT: PASS' "$LOG"            || why+=("no-pass-line")
if [[ ${#why[@]} -eq 0 ]]; then
  echo "PASS  $P $TEST seed=$SEED $* ($LOG)"; exit 0
else
  echo "FAIL  $P $TEST seed=$SEED $* [${why[*]}] ($LOG)"
  grep -E 'UVM_(ERROR|FATAL) [^:]|^(\[[0-9]+\] )?%Error' "$LOG" | head -6 | sed 's/^/      /'
  exit 1
fi
