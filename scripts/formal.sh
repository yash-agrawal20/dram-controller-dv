#!/usr/bin/env bash
# formal.sh: run the Stage 8 SymbiYosys jobs (formal/mc_formal.sby; results in docs/formal_report.md).
#
# Usage: scripts/formal.sh [task ...]          tasks: bmc prove cover live kind_t kind_r kind_w kind_q kind_c kind_s
#                                              (default: all)
#        MUT=<n> scripts/formal.sh [task ...]  the same jobs on Stage 7 mutant n (mutants/patches/Mnn.patch
#                                              applied to the copy): the negative control
#        LIVE_N=<n> / CAP_MAX=<n>              override the harness parameters (fv_top.sv)
#        BMC_DEPTH=<n>                         override the bmc depth (default 30)
#        BMC_KEEP="<pattern>"                  bmc checks only the assertions matching it (e.g. '*a_C06')
#
# The sources are copied to $WORK_ROOT/formal[_mutNN]/src; sby writes <work>/mc_formal_<task>/. Prints one line
# per task: PASS / FAIL / UNKNOWN and the time, and for a FAIL the failing properties.
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/env.sh" || exit 1
cd "$MC_ROOT"
TAG=""; [[ -n "${MUT:-}" ]] && TAG="_mut$(printf '%02d' "$MUT")"
W="$WORK_ROOT/formal$TAG"
rm -rf "$W/src"; mkdir -p "$W/src/rtl"
cp rtl/*.sv "$W/src/rtl/"
if [[ -n "${MUT:-}" ]]; then
  P="mutants/patches/M$(printf '%02d' "$MUT").patch"
  ( cd "$W/src" && patch -s -p1 ) < "$P" || { echo "formal.sh: $P does not apply" >&2; exit 2; }
fi
mv "$W/src/rtl/"*.sv "$W/src/"; rmdir "$W/src/rtl"
cp tb/sva/dram_timing_checker.sv tb/sva/mc_ctrl_checker.sv tb/sva/mc_bind.sv formal/fv_top.sv "$W/src/"
SBY="$W/mc_formal.sby"
sed -e "s/--top fv_top/--top fv_top -G LIVE_N=${LIVE_N:-200} -G CAP_MAX=${CAP_MAX:-8}/" \
    -e "s/^bmc: depth 30$/bmc: depth ${BMC_DEPTH:-30}/" formal/mc_formal.sby > "$SBY"
if [[ -n "${BMC_KEEP:-}" ]]; then
  sed -i "s|^flatten$|flatten\nbmc: chformal -assert -remove fv_top/t:\$check fv_top/${BMC_KEEP} %d|" "$SBY"
fi
path_run
TASKS=("$@"); [[ ${#TASKS[@]} -eq 0 ]] && TASKS=(kind_t kind_r kind_w kind_q kind_c kind_s prove cover bmc live)
rc=0
cd "$W"
for t in "${TASKS[@]}"; do
  t0=$(date +%s)
  sby -f mc_formal.sby "$t" > "sby_$t.log" 2>&1
  st=$(head -1 "mc_formal_$t/status" 2>/dev/null | awk '{print $1}')
  printf '%-6s %-8s %5ds' "$t" "${st:-ERROR}" $(( $(date +%s) - t0 ))
  if [[ "$st" == FAIL ]]; then
    echo -n "  $(grep -ohE 'Assert(ion)? failed in [^:]*: [^ ]+|failed assertion [^ ]+' "mc_formal_$t/logfile.txt" | sort -u | head -5 | tr '\n' ' ')"
    rc=1
  elif [[ "$st" != PASS ]]; then
    rc=1
  fi
  echo
done
exit $rc
