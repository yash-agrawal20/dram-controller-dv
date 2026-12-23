#!/usr/bin/env bash
# lint.sh: RTL lint gate (docs/rtl_design.md "Coding rules"), for every profile:
#   Verilator --lint-only -Wall  and  Yosys with the slang front end (read_slang + proc + check).
#   Also the Stage 5 SVA checkers in their synthesis view (-D SYNTHESIS), which formal reads.
# Usage: scripts/lint.sh [top]   (default top: mc_lite; run from the junction)
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/env.sh" || exit 1
TOP="${1:-mc_lite}"
OUT="$WORK_ROOT/lint"; mkdir -p "$OUT"
cd "$MC_ROOT"
mapfile -t FILES < <(grep -vE '^\s*(#|$)' rtl/rtl.f)
WFILES=(); for f in "${FILES[@]}"; do WFILES+=("$(cygpath -m "$MC_ROOT/$f")"); done
path_run
fail=0
for P in DDR4 LPDDR4 HBM2; do
  DEF=(); YDEF=""
  [[ "$P" != DDR4 ]] && DEF=("+define+MC_PROFILE_$P") && YDEF="-D MC_PROFILE_$P"
  printf '%-8s verilator -Wall ... ' "$P"
  if verilator_bin --lint-only -Wall "${DEF[@]}" --top-module "$TOP" "${FILES[@]}" > "$OUT/vl_$P.log" 2>&1; then
    echo -n "clean   "
  else
    echo -n "FAIL    "; fail=1
  fi
  printf 'yosys-slang ... '
  if yosys -m slang -p "read_slang $YDEF --top $TOP ${WFILES[*]}; proc; check -assert" > "$OUT/ys_$P.log" 2>&1; then
    echo "clean"
  else
    echo "FAIL"; fail=1
  fi
  # Stage 5 checkers, synthesis view (what formal reads): same two tools
  for C in dram_timing_checker mc_ctrl_checker; do
    printf '%-8s %-20s ' "" "$C"
    if verilator_bin --lint-only -Wall -DSYNTHESIS "${DEF[@]}" --top-module "$C" rtl/mc_cfg_pkg.sv rtl/mc_pkg.sv \
         "tb/sva/$C.sv" > "$OUT/vl_${C}_$P.log" 2>&1 \
       && yosys -m slang -p "read_slang -D SYNTHESIS $YDEF --top $C $(cygpath -m "$MC_ROOT/rtl/mc_cfg_pkg.sv") $(cygpath -m "$MC_ROOT/rtl/mc_pkg.sv") $(cygpath -m "$MC_ROOT/tb/sva/$C.sv"); proc; check -assert" > "$OUT/ys_${C}_$P.log" 2>&1; then
      echo "clean"
    else
      echo "FAIL"; fail=1
    fi
  done
done
if [[ $fail -ne 0 ]]; then
  echo "--- first problems:"
  cat "$OUT"/vl_*.log | grep -E '^%(Warning|Error)' | sort | uniq -c | sort -rn | head -25
  grep -hE 'ERROR|Error|error:|Warning' "$OUT"/ys_*.log | sort | uniq -c | sort -rn | head -15
fi
[[ $fail -eq 0 ]] && echo "LINT: PASS" || echo "LINT: FAIL (logs in $OUT)"
exit $fail
