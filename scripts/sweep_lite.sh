#!/usr/bin/env bash
# sweep_lite.sh: Stage 4 gate. mc_lite + DRAM model, random traffic in every policy mode, plus the
# starvation test with the cap on and off, for each profile.
# Usage: scripts/sweep_lite.sh [seeds (default 3)] [ops (default 1500)]
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
SEEDS="${1:-3}"; N="${2:-1500}"
MODES=("" "+FCFS" "+CLOSED" "+ADAPT" "+XOR" "+NOPOSTPONE" "+NOSTARVE" "+CAP=64 +WMLO=2 +WMHI=6"
       "+FCFS +CLOSED +XOR" "+ADAPT +XOR +CAP=32")
pass=0; fail=0
for P in DDR4 LPDDR4 HBM2; do
  M=("${MODES[@]}"); [[ $P == LPDDR4 ]] && M+=("+REFPB" "+REFPB +XOR +CLOSED")
  for m in "${M[@]}"; do
    for s in $(seq 1 "$SEEDS"); do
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
