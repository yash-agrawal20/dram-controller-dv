#!/usr/bin/env bash
# run_sva_neg.sh: Stage 5 negative control for the controller assertions (C01, C02, C05).
# Each case forces a fault into mc_lite (tb_lite +INJECT=...) and must FAIL with exactly its expected rules
# among the SVA failures, the command-bus checker staying clean. C01's fault (ref_urgent forced low) also
# lets requests issue while refresh is urgent, which C06 (added in Stage 7) checks, so C01 expects both. (The command-bus rules have their own
# negative control: every illegal sequence of the model self-test, scripts/run_model_selftest.sh.)
# Usage: scripts/run_sva_neg.sh [DDR4|LPDDR4|HBM2 ...]      (default: all three)
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
source scripts/env.sh || exit 1
PROFILES=("$@"); [[ ${#PROFILES[@]} -eq 0 ]] && PROFILES=(DDR4 LPDDR4 HBM2)
CASES=("C01|C01 C06|+INJECT=C01 +TREFI=150 +N=600" "C02|C02|+INJECT=C02 +TEST=starve" "C05|C05|+INJECT=C05 +N=600")
pass=0; fail=0
for P in "${PROFILES[@]}"; do
  for c in "${CASES[@]}"; do
    rule="${c%%|*}"; rest="${c#*|}"; want="${rest%%|*} "; args="${rest#*|}"
    # shellcheck disable=SC2086
    bash scripts/run_lite.sh "$P" $args +SEED=1 > /dev/null 2>&1; rc=$?
    TAG="$(printf '%s' "$args +SEED=1" | tr -c 'A-Za-z0-9=' '_')"
    LOG="$WORK_ROOT/lite_$P/run_$TAG.log"
    got=$(awk '/^SVA_STAT [A-Z][0-9][0-9] trig/ && $6 > 0 {print $2}' "$LOG" | sort -u | tr '\n' ' ')
    if [[ $rc -ne 0 && "$got" == "$want" ]]; then
      pass=$((pass+1)); echo "$P $rule: caught ($(grep -c 'SVA FAIL' "$LOG") printed, $(awk -v r=$rule '$1=="SVA_STAT" && $2==r && $3=="trig" {print $6}' "$LOG") failing cycles)"
    else
      fail=$((fail+1)); echo "$P $rule: NOT as expected (bench rc $rc, SVA rules failing: '${got}', expected '${want}')"
    fi
  done
done
echo "SVA_NEG: $pass pass, $fail fail"
[[ $fail -eq 0 ]]
