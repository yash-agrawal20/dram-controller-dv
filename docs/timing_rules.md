# Timing and protocol rules

This list is the contract between four parts of the project. Each rule ID appears in all of them:
- the **DRAM model** (`tb/model/dram_model.sv`) reports a violation by rule ID,
- the **SVA checker** (`tb/sva/dram_timing_checker.sv`) has one assertion and one cover per rule,
- the **timing tracker** (`rtl/timing_tracker.sv`) must never allow a command a rule forbids,
- **formal** (`formal/`) proves the checker's assertions on the reduced configuration.

Values per profile are in `docs/timing_table.md` (generated). The rule forms follow Ramulator 2.1's
`timing_constraints` tables (`ddr4.py`, `hbm2.py`) and Ramulator 1's `LPDDR4.cpp` for the REFpb rules.
They are a subset of the public JEDEC rules, enough for this controller. This is not a compliance claim.

## Notation

- `burst` = BL/2 clocks: how long one burst occupies the data bus (DDR4 4, LPDDR4 8, HBM2 2).
- `A -> B >= X`: if command A is issued at cycle t, command B may be issued at t + X at the earliest.
- RD includes RDA, and WR includes WRA, unless a rule names RDA or WRA itself. PRE is per bank; PREA closes all banks.
- Scope: **bank** = same bank; **BG** = same bank group (any bank in it); **rank** = any bank. With one
  rank (plan decision P8), the rank rules apply to the whole channel. With no bank groups (LPDDR4), the
  _L and _S values are equal, so the BG rules add nothing.

## Timing rules

| ID | Scope | Rule | Minimum gap |
|---|---|---|---|
| T01 | bank | ACT -> ACT | tRC |
| T02 | bank | ACT -> RD | tRCD_RD |
| T03 | bank | ACT -> WR | tRCD_WR |
| T04 | bank | ACT -> PRE | tRAS |
| T05 | bank | PRE -> ACT | tRP |
| T06 | bank | RD -> PRE | tRTP |
| T07 | bank | WR -> PRE | CWL + burst + tWR |
| T08 | bank | RDA -> ACT | tRTP + tRP |
| T09 | bank | WRA -> ACT | CWL + burst + tWR + tRP |
| T10 | BG | ACT -> ACT (different bank) | tRRD_L |
| T11 | BG | RD -> RD | tCCD_L |
| T12 | BG | WR -> WR | tCCD_L |
| T13 | BG | WR -> RD | CWL + burst + tWTR_L |
| T14 | rank | ACT -> ACT (different bank) | tRRD_S |
| T15 | rank | **tFAW**: at most 4 ACTs in any window of tFAW cycles (ACT n -> ACT n+4) | tFAW |
| T16 | rank | RD -> RD | tCCD_S |
| T17 | rank | WR -> WR | tCCD_S |
| T18 | rank | WR -> RD | CWL + burst + tWTR_S |
| T19 | rank | RD -> WR | tRTW |
| T20 | rank | ACT -> PREA | tRAS |
| T21 | rank | RD -> PREA | tRTP |
| T22 | rank | WR -> PREA | CWL + burst + tWR |
| T23 | rank | PREA -> ACT | tRPab |
| T24 | rank | ACT -> REF | tRC |
| T25 | rank | PRE -> REF | tRP |
| T26 | rank | PREA -> REF | tRPab |
| T27 | rank | RDA -> REF | tRTP + tRP |
| T28 | rank | WRA -> REF | CWL + burst + tWR + tRP |
| T29 | rank | REF -> any command | tRFC |
| T30 | bank | REFpb -> ACT, REFpb -> REFpb (same bank) | tRFCpb |
| T31 | bank | PRE -> REFpb (same bank) | tRP |
| T32 | rank | ACT <-> REFpb (different banks, both directions) | tRRD_S |
| T33 | rank | REFpb -> REF | tRFCpb |
| T34 | rank | REF -> REFpb | tRFC (covered by T29) |

Notes:
- The scopes nest. A rule at BG scope also applies within a single bank, and a rule at rank scope also
  applies within a BG. Where two rules cover the same command pair, the larger gap binds. For example, two
  RDs to the same bank group are bound by tCCD_L, not by tCCD_S. The model and the checker therefore check a
  same-group pair only against the _L rule and a different-group pair only against the _S rule, so one wrong gap
  gives one report ([dram_model.md](dram_model.md), "Rule partition").
- T15 needs the times of the last 4 ACTs, kept as a sliding window. A counter that resets every tFAW
  cycles is not equivalent: it allows 8 ACTs in a window that straddles the reset. Mutant M-FAW tests this.
- On LPDDR4 (tFAW = 64 = 4 x tRRD_S) and HBM2 (tFAW = 15 < 4 x tRRD_S = 16), tRRD alone keeps any 5 ACTs
  at least tFAW apart. T15 can never delay an ACT there, so its "5th ACT delayed by the window" cover is
  only reachable on DDR4. `gen_cfg.py` reports this as a warning, and the coverage report explains it.
- T30-T34 apply only when the profile has `refpb: true` (LPDDR4). There they follow Ramulator 1's
  LPDDR4 table: REFpb counts as an ACT for tRRD.
- Not modelled (scope, stated in the README): tPPD (LPDDR4 PRE to PRE), tRREFD (HBM2), rank-to-rank
  timing (one rank), power-down and self-refresh timings, MRS/ZQ timing beyond the simplified init delay.

## Data-bus rules (derived)

| ID | Rule |
|---|---|
| D01 | Read data occupies the bus for cycles [t+CL, t+CL+burst) after a RD at t. |
| D02 | Write data occupies the bus for cycles [t+CWL, t+CWL+burst) after a WR at t. |
| D03 | No two bursts overlap on the data bus. T16, T17 and T19 imply this when `gen_cfg.py`'s sanity rules hold (tCCD_S >= burst, tRTW >= CL + burst - CWL). The model checks it directly anyway, as an independent check. |

## Protocol (state) rules

| ID | Rule |
|---|---|
| S01 | ACT only to a closed (idle) bank. |
| S02 | RD/WR only to an open bank. |
| S03 | REF only when every bank is closed. |
| S04 | REFpb only to a closed bank, and only on a profile with `refpb: true`. |
| S05 | No command except NOP before the init sequence completes, other than the init sequence's own MRS. |
| S06 | Each command's address fields are in range for the profile (bank group, bank, row, column). |

## Controller rules (properties of this design, not of the DRAM)

| ID | Rule |
|---|---|
| C01 | Refresh debt (REFs owed) never exceeds 8 (`REF_POSTPONE_MAX`). |
| C02 | With the starvation cap on, no queued request is older than the cap N without being served next. |
| C03 | PRE is never sent to a closed bank. JEDEC allows it as a no-op, but in this controller it would mean the bank state is out of sync. |
| C04 | At most one command per cycle (plan decision P9). This holds by construction, because the bus carries one command, so the checker only asserts that the command encoding is legal. |
| C05 | Per AXI ID, read responses come back in request order (plan decision P5). |
| C06 | While the refresh is urgent (debt at 8, or any debt with postponing off), no ACT, RD or WR is issued for a request: to any bank in all-bank mode, to the bank being refreshed in per-bank mode. Added in Stage 7 (mutant M21). |
| C07 | Per-bank mode: every bank is refreshed within (N_BANKS + 10) tREFIpb, counted from the first per-bank interval end. Round robin with a debt of at most 8 needs N_BANKS + 8. Added in Stage 7 (mutant M20). |
| C08 | FR-FCFS, outside head-of-line mode: no ACT or PRE for a request while a row-hit CAS is a candidate. White-box (reads the scheduler's candidate set). Added in Stage 7 (mutant M25). |
| C09 | The age matrix agrees with arrival order (the queues' wait counters); a read and a write queued together: the read is older (D4). White-box. Added in Stage 7 (mutant M27). |
