#!/usr/bin/env bash
# sweep_lite.sh: Stage 4 gate. mc_lite + DRAM model, random traffic in every policy mode, plus the
# starvation test with the cap on and off, for each profile. The Stage 5 checkers are bound into mc_core, so
# every run also checks every SVA rule. The +TREFI modes shorten the refresh interval (refresh stress, Stage 5):
# the debt reaches its limit, so urgent refresh, PREA and every refresh rule are exercised under load. They run
# 3x the seeds: refresh-boundary covers are rare events (HBM2's RD -> PREA at tRTP needs seeds 4-9).
# Usage: scripts/sweep_lite.sh [seeds (default 3)] [ops (default 1500)]
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
SEEDS="${1:-3}"; N="${2:-1500}"
MODES=("" "+FCFS" "+CLOSED" "+ADAPT" "+XOR" "+NOPOSTPONE" "+NOSTARVE" "+CAP=64 +WMLO=2 +WMHI=6"
       "+FCFS +CLOSED +XOR" "+ADAPT +XOR +CAP=32" "+TREFI=1000" "+TREFI=1000 +CLOSED +XOR" "+TREFI=1000 +ADAPT")
pass=0; fail=0
for P in DDR4 LPDDR4 HBM2; do
  M=("${MODES[@]}"); [[ $P == LPDDR4 ]] && M+=("+REFPB" "+REFPB +XOR +CLOSED" "+REFPB +TREFIPB=300")
  for m in "${M[@]}"; do
    NS=$SEEDS; [[ $m == *TREFI* ]] && NS=$((SEEDS * 3))
    for s in $(seq 1 "$NS"); do
      # shellcheck disable=SC2086
      if out=$(bash scripts/run_lite.sh "$P" $m +SEED="$s" +N="$N" 2>&1); then pass=$((pass+1))
      else fail=$((fail+1)); echo "FAIL $P '$m' seed $s"; echo "$out" | grep -E "ERROR|VIOLATION" | head -5; fi
    done
  done
  for c in "" "+NOSTARVE"; do
    # shellcheck disable=SC2086
    if out=$(bash scripts/run_lite.sh "$P" +TEST=starve $c 2>&1); then pass=$((pass+1))
    else fail=$((fail+1)); echo "FAIL $P starve '$c'"; echo "$out" | grep -E "ERROR|starve" | head -5; fi
  done
done
echo "SWEEP_LITE: $pass pass, $fail fail"
[[ $fail -eq 0 ]]
