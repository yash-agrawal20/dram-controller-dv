# DRAM model (Stage 3)

`tb/model/dram_model.sv` is the behavioural DRAM device used behind the controller in every bench from Stage 4 on.
It has the same port list as the Stage 2 data-only stub (`tb/stage2/dram_stub.sv`), so it drops in without changes.

## What it does

- **Storage.** One sparse entry per burst, keyed {row, bank, column}. Unwritten bytes read as 0xFF, and masked
  bytes of a write keep their old value (0xFF if never written).
- **Read data (D01).** For a RD or RDA sampled at cycle t, beat 0 is sampled by the controller at t + CL, and the
  burst's beats follow back to back.
- **Checks.** On every command it checks the rules of [timing_rules.md](timing_rules.md): T01-T33, D02, D03,
  S01-S06 and C03. The timing values come from the `tim` input (the timing registers), not from constants, so a
  test that reprograms the timing registers is checked against the new values.
- **Reports.** Each violation is printed with its rule ID, both commands with their banks and cycles, the gap
  and the minimum, for example:

  ```
  DRAM_MODEL VIOLATION [T11] @27466 RD b0 @27461 -> RD b1 @27466: gap 5 < tCCD_L = 6
  ```

  Every violation is counted per rule (`viol[rule]`, `count(rule)`, `n_viol`). A bench fails on `n_viol != 0`.
  Up to `MAX_PRINT` messages are printed per rule (default 5); all of them are counted.

## Rule partition

So that one wrong gap gives one report, each command pair is checked against exactly one rule of a family:

| Pair | Checked against |
|---|---|
| ACT -> ACT, same bank | T01 only. T10 and T14 are "different bank" rules. |
| Two commands in the same bank group (profile with groups) | the _L rule (T10-T13). gen_cfg.py checks L >= S, so the S rule adds nothing. |
| Two commands in different bank groups, or any two on a profile without groups | the _S rule (T14, T16-T18). |
| REF -> REFpb | T29 (REF -> any command). T34 is listed in the rule table but has no check of its own. |

The SVA checker (Stage 5) uses the same partition, so the two report the same IDs.

## Rules that fire together

Some violations cannot happen alone. The profile's numbers force a second rule to fire with them. The self-test
works out each of these from the profile's values, not from a fixed list per profile:

| Illegal case | Also fires | Why |
|---|---|---|
| T15 on LPDDR4 and HBM2 | T14 | tFAW <= 4 x tRRD_S, so the 5th ACT can only be inside tFAW if some ACT gap is below tRRD_S. |
| T16 / T11 when tCCD - 1 < burst | D03 | The two read bursts overlap on the data bus. On all three profiles tCCD_S = burst. |
| T17 / T12 when tCCD - 1 < burst | D03, D02 | Two overlapping write bursts. One bus cannot carry both, so beats of the first are missing. |
| D03 (read then write) | T19 | gen_cfg.py requires tRTW >= CL + burst - CWL, so a bus overlap always breaks tRTW. |

## Self-test

`tb/model/tb_model_selftest.sv`, run with `scripts/run_model_selftest.sh` (all three profiles by default).
It drives the command bus directly. For each rule that applies to the profile:

- **legal:** the rule's critical gap is exactly its minimum. The model must report nothing.
- **illegal:** the same sequence with the gap one cycle short, or the state-rule variant (for example, ACT to a
  bank that is still open). The model must report exactly the expected set: the rule, plus a companion from the
  table above if the profile forces one.

The sequences place every other command far enough away that only the targeted rule is at its limit. For
example, T01 uses ACT, RDA, ACT rather than ACT, PRE, ACT: on all three profiles tRC = tRAS + tRP, so with a PRE in
between, a short tRC would always also be a short tRP. A data test also writes a full burst and a masked burst,
then reads both back and checks the data and that beat 0 arrives exactly CL after the RD.

Rules that do not apply to a profile are reported as n/a:

- T10-T13 on LPDDR4 (no bank groups);
- T30-T34 on DDR4 and HBM2 (no per-bank refresh). S04 there has only an illegal case: any REFpb;
- S06 on DDR4 and HBM2. Every address field is exactly the width of its range, so no value is out of range. On
  LPDDR4 a nonzero bank group fires it.

### Results (2026-12-23)

| Profile | Checks | Passed | Rule cases | n/a |
|---|---|---|---|---|
| DDR4-2400 | 74 | 74 | 37 | 8 |
| LPDDR4-3200 | 83 | 83 | 41 | 4 |
| HBM2 | 74 | 74 | 37 | 8 |

### Does the self-test catch model bugs?

Three bugs were planted in the model one at a time and the DDR4 self-test was run on each:

| Planted bug | Self-test result |
|---|---|
| Every gap check off by one (`<=` instead of `<`) | 39 checks fail: every boundary-legal case |
| tFAW window holds 5 ACTs instead of 4 | T15 illegal fails (nothing fires) |
| T11 checked with tCCD_S instead of tCCD_L | T11 illegal fails (nothing fires) |

### Behind the controller

`MODEL=1 scripts/run_basic.sh <profile> ...` runs the Stage 2 directed bench with the model in place of the stub.
On 2026-12-23 the sweep gave 39 of 39 PASS with 0 violations: 3 profiles x {open, closed, XOR, no postpone} x
3 seeds, plus LPDDR4 per-bank refresh x 3 seeds. The per-bank refresh runs issued 53 REFpb commands and the
closed-page runs issued only RDA/WRA, so the model checked real traffic in both modes. The Stage 4 bench uses the
model by default.

## Not checked

- The rules the rule table lists as not modelled: tPPD, tRREFD, rank-to-rank timing, power-down, and MRS/ZQ
  timing beyond the simplified init sequence.
- C01, C02, C04 and C05 are properties of the controller, not of the DRAM. The SVA checker (Stage 5) and formal
  (Stage 8) check them. The model checks C03 because it is the natural place to see a PRE to a closed bank.
- Refresh rate: the model does not check that REFs arrive often enough. The controller's refresh debt (C01) does.
