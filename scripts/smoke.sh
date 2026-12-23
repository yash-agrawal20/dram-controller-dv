#!/usr/bin/env bash
# smoke.sh: Stage 1 gate checks (run from the junction: cd ~/dv-tools/dram-controller-dv).
#   1. generated outputs are up to date with cfg/*.yaml
#   2. per profile: Verilator lint (-Wall), Verilator build+run printing every value (compared with
#      the JSON), and Yosys reading the package (the RTL must stay in Yosys's SV subset, risk R1)
#   3. SymbiYosys prove + cover on a small counter
# The UVM smoke test is separate (scripts/smoke_uvm.sh): it takes ~10 minutes to compile.
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/env.sh" || exit 1
PY="$MC_ROOT/.venv/Scripts/python.exe"
OUT="$WORK_ROOT/smoke"; mkdir -p "$OUT"
fail=0
step() { printf '%-52s' "$1"; }
ok()   { echo "PASS"; }
bad()  { echo "FAIL ($1)"; fail=1; }

cd "$MC_ROOT"
step "gen_cfg --check"
"$PY" scripts/gen_cfg.py --check > "$OUT/gen_cfg.log" 2>&1 && ok || bad "see $OUT/gen_cfg.log"

for prof in DDR4:ddr4_2400 LPDDR4:lpddr4_3200 HBM2:hbm2; do
  P="${prof%%:*}"; J="${prof#*:}"
  DEF=""; [[ "$P" != DDR4 ]] && DEF="+define+MC_PROFILE_$P"
  YDEF=""; [[ "$P" != DDR4 ]] && YDEF="-D MC_PROFILE_$P"
  path_run
  step "$P: verilator --lint-only -Wall"
  verilator_bin --lint-only -Wall $DEF rtl/mc_cfg_pkg.sv tb/smoke/cfg_smoke.sv --top-module cfg_smoke \
      > "$OUT/lint_$P.log" 2>&1 && ok || bad "see $OUT/lint_$P.log"
  step "$P: verilator build + values match JSON"
  ( path_build; verilator_bin --binary -Wno-fatal $DEF rtl/mc_cfg_pkg.sv tb/smoke/cfg_smoke.sv \
      --top-module cfg_smoke --Mdir "$OUT/obj_$P" -j 1 ) > "$OUT/build_$P.log" 2>&1 \
    && "$OUT/obj_$P/Vcfg_smoke.exe" > "$OUT/run_$P.log" 2>&1 \
    && tr -d '\r' < "$OUT/run_$P.log" > "$OUT/run_$P.txt" \
    && "$PY" scripts/check_cfg_print.py "cfg/generated/$J.json" "$OUT/run_$P.txt" >> "$OUT/run_$P.txt" 2>&1 \
    && ok || bad "see $OUT/build_$P.log / run_$P.txt"
  # Yosys front end is yosys-slang (read_slang), as in the bridge's formal flow: plain read_verilog
  # rejects an import inside a module body. Native yosys needs C:/ paths, hence cygpath -m.
  step "$P: yosys read_slang + proc"
  yosys -m slang -p "read_slang -D SYNTHESIS $YDEF $(cygpath -m "$MC_ROOT/rtl/mc_cfg_pkg.sv") $(cygpath -m "$MC_ROOT/tb/smoke/cfg_smoke.sv") --top cfg_smoke; proc; opt; stat" \
      > "$OUT/yosys_$P.log" 2>&1 && grep -q "Build succeeded: 0 errors" "$OUT/yosys_$P.log" && grep -q "End of script" "$OUT/yosys_$P.log" && ok || bad "see $OUT/yosys_$P.log"
done

path_run
step "sby prove + cover (formal/smoke)"
rm -rf "$OUT/sby"; mkdir -p "$OUT/sby"; cp formal/smoke/* "$OUT/sby/"
( cd "$OUT/sby" && sby -f smoke.sby ) > "$OUT/sby.log" 2>&1 \
  && grep -q "^PASS" "$OUT/sby/smoke_prove/status" 2>/dev/null \
  && grep -q "^PASS" "$OUT/sby/smoke_cover/status" 2>/dev/null \
  && ok || bad "see $OUT/sby.log"

[[ $fail -eq 0 ]] && echo "SMOKE: PASS" || echo "SMOKE: FAIL"
exit $fail
