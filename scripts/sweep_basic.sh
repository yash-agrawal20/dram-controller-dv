#!/usr/bin/env bash
# sweep_basic.sh: the Stage 2 directed bench (mc_core alone) in every policy mode, 3 seeds, all profiles.
# The Stage 5 checkers are bound into mc_core, so every run also checks every SVA rule.
# Usage: scripts/sweep_basic.sh [seeds (default 3)] [ops (default 400)]      MODEL=1: the checking DRAM model
#        replaces the data-only stub.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
SEEDS="${1:-3}"; N="${2:-400}"
MODES=("" "+CLOSED" "+XOR" "+NOPOSTPONE" "+CLOSED +XOR" "+FCFS")
pass=0; fail=0
for P in DDR4 LPDDR4 HBM2; do
  M=("${MODES[@]}"); [[ $P == LPDDR4 ]] && M+=("+REFPB")
  for m in "${M[@]}"; do
    for s in $(seq 1 "$SEEDS"); do
      # shellcheck disable=SC2086
      if out=$(bash scripts/run_basic.sh "$P" $m +SEED="$s" +N="$N" 2>&1); then pass=$((pass+1))
      else fail=$((fail+1)); echo "FAIL $P '$m' seed $s"; echo "$out" | grep -E "ERROR|FAIL" | head -5; fi
    done
  done
done
echo "SWEEP_BASIC (MODEL=${MODEL:-0}): $pass pass, $fail fail"
[[ $fail -eq 0 ]]
