# Formal report (Stage 8)

SymbiYosys proofs of the controller's timing, protocol and controller rules (docs/timing_rules.md) on `mc_core` in a
reduced configuration. Harness: [formal/fv_top.sv](../formal/fv_top.sv); jobs: [formal/mc_formal.sby](../formal/mc_formal.sby);
runner: `scripts/formal.sh [task ...]` (`MUT=<n>` runs a Stage 7 mutant; `BMC_DEPTH`, `BMC_KEEP`, `LIVE_N`, `CAP_MAX`
override the job). Tools: OSS CAD Suite (yosys-slang front end, SymbiYosys, Yices 2 via smtbmc, ABC PDR).

## Result per property

"Unbounded" means proved for every reachable state, not up to a depth. k-induction proves the target together with
the helper invariants listed below; each k-induction job keeps only its targets and their helpers (every other
assertion is removed with `chformal`), so a job proves exactly what its row says.

| Property | Rule (docs/timing_rules.md) | Result | Engine, job | Time |
|---|---|---|---|---|
| T01-T33 | every timing rule (ACT/CAS/PRE gaps, tFAW, turnarounds, refresh, tRFC, init) | unbounded | 4-induction, smtbmc + Yices, `kind_t` | 13 s |
| C01 | refresh debt <= 8 | unbounded | 20-induction, smtbmc + Yices, `kind_r` | 92 s |
| C06 | urgent refresh holds requests back | unbounded | same job, `kind_r` | (same) |
| no_overflow | the RTL debt counter's sticky overflow flag never sets | unbounded | same job, `kind_r` | (same) |
| D02 | write data on the bus for [WR + CWL, + burst) | unbounded | 4-induction, `kind_w` | 9 s |
| no_wr_late | the write data FIFO never sends a burst late | unbounded | same job, `kind_w` | (same) |
| C05 | per-ID read release order | unbounded | 4-induction, `kind_q` | 268 s |
| C09 | the age matrix agrees with the wait counters | unbounded | same job, `kind_q` | (same) |
| no_orphan | read data never arrives without its read at the head of rd_return | unbounded | same job, `kind_q` | (same) |
| C02 | starvation cap: once the oldest has waited STARVE_CAP, only it is served | unbounded | 4-induction, `kind_c` | 206 s |
| S01, S02, S03, C03 | ACT only to a closed bank, CAS only to an open one, REF only with all closed, PRE only to an open bank | unbounded | 4-induction, `kind_s` | 7 s |
| C04, CFG, D01, D03, S04, S05, S06, C08 | legal command encoding, the checker's data-bus window fits CL and CWL, read data on the bus at [RD + CL, + burst), no two bursts overlap, REFpb legality, nothing but init MRS before init, address fields in range, row hits first | unbounded | ABC PDR, `prove` | 34 s |
| C07 | per-bank refresh coverage | vacuous here (per-bank refresh off in FORMAL); unbounded by PDR as stated, simulation result on LPDDR4 | ABC PDR, `prove` | (same) |
| a_live | with the cap on (or FCFS) and a fair response port, no request waits > 200 cycles | **not proved**: PDR ran 20 min to frame 50 with no counterexample, which cannot violate 200 that early, so this is no evidence | ABC PDR, `live` | stopped |
| a_prog | lemma for a_live: in head-of-line mode a request leaves a queue at least every 40 cycles | **not proved**: PDR stopped at 30 min at frame 42; a violation needs about 50 cycles (init + cap + 41), so also no evidence | ABC PDR, `prog` | 30 min (stopped) |

Every rule of docs/timing_rules.md in the FORMAL configuration is proved unbounded except the liveness bound (spec 8
item 3). Of the spec's list: every checker assertion (item 1) and refresh debt <= 8 (item 2) are proved unbounded;
"age <= N with the cap on" (item 3) is not.

## What is modelled

**Design under proof:** `mc_core`: scheduler, bank state, timing tracker, refresh, read and write queues, age matrix,
write data path and read return, with both checkers bound in as in simulation (tb/sva/mc_bind.sv). The AXI and APB front
ends are not in the proof.

**Reduced configuration** (spec 8), the `FORMAL` profile ([cfg/formal.yaml](../cfg/formal.yaml), generated into
`mc_cfg_pkg.sv` like the device profiles):

| Item | FORMAL | Device profiles |
|---|---|---|
| Banks | 2 bank groups x 2 banks | 16 / 8 / 16 |
| Rows, burst columns | 4, 2 | real |
| Queue depth (read, write) | 4, 4 | 16, 16 |
| AXI ID width | 2 | 4 |
| Wait counter width (`WAIT_W`) | 8 | 16 |
| Timing counter widths | 4 / 6 | 8 / 16 |
| Write data FIFO | 4 | 8 |
| Timing | CL 3, CWL 2, tRCD 2, tRP 2, tRPab 3, tRAS 4, tRC 6, tRRD 1/2, tFAW 6, tCCD 2/3, tWTR 1/2, tRTW 3, tRTP 2, tWR 3, tRFC 5, tREFI 16 | datasheet |

The values are small but keep every relation the generator checks (tRC = tRAS + tRP, every `_L` > `_S`,
tFAW > 4 x tRRD_S so tFAW can delay an ACT, tRPab > tRP), so every rule can be the one that binds. The widths are
`mc_pkg.sv` parameters selected by the profile; the RTL is the same source as in simulation.

**Environment (assumptions in fv_top.sv):**
- Reset low in the first cycle, high after.
- Requests: every read and write request input is free in every cycle (any ID, address, length, error flag, data,
  mask). No ordering or rate assumption.
- Configuration: CTRL and the policy registers are free but constant for the whole trace (they are written only while
  the controller is idle, P7). One proof therefore covers FCFS and FR-FCFS, cap on and off, open / closed / adaptive page,
  both address maps, postponing on and off. Limits: STARVE_CAP in 1..8, ADAPT_K <= 4, WM_LO < WM_HI <= 4, page policy
  value 3 (reserved) excluded.
- Timing registers hold their reset values (the FORMAL profile).
- Per-bank refresh is off: the FORMAL profile has bank groups, and per-bank refresh exists only on LPDDR4 (no bank
  groups). C07 is therefore vacuous here; per-bank refresh remains a simulation result (Stages 4-7, LPDDR4).
- DRAM read data returns as `dram_model` returns it (beat 0 at RD + CL); its value is free.
- The response port: `rsp_ready` is free. Only the liveness job adds a fairness assumption: it is never low for more
  than 2 cycles in a row.

## Helper invariants

All under `ifdef HELPERS` in fv_top.sv, each an assertion (so each is proved, not assumed).

| Helper | Statement | Used by |
|---|---|---|
| h_t_bank | per bank, for T01-T09 and T23: if the last command A on the bus was e < X cycles ago, the tracker's down-counter for the follow-on command is >= X - 1 - e | kind_t, kind_w, kind_r, kind_q |
| h_t_grp | the same per bank group for T10-T13 | same |
| h_t_rank | the same rank-wide for T14, T16-T19 | same |
| h_t_ref | the same for T29 (REF -> any command, tRFC) via the tracker's refresh-busy counter | same |
| h_t_faw | tFAW (T15): if the k-th most recent ACT is younger than tFAW, at least k + 1 window slots still hold >= tFAW - 1 - its age | same |
| h_t_init | until init completes the bus carried no REF | same |
| h_b_cnt | every tracker counter is at most the largest value any rule loads into it | kind_r |
| h_r_timer | the checker's shadow refresh timer equals the RTL's | kind_r |
| h_r_debt | the checker's shadow refresh debt equals the RTL's | kind_r |
| h_w_ptr | write data FIFO: write pointer = read pointer + count; beat 0 when idle | kind_w |
| h_w_head | the head burst is due now or later when idle, and exactly `beat` cycles past due while sending | kind_w |
| h_w_gap | queued bursts are at least a burst apart, none due later than CWL - 1 from now | kind_w |
| h_w_new | the newest queued burst is due CWL - 1 cycles after the newest WR on the bus | kind_w |
| h_w_bus | the checker's expected write-data bitmap equals the beats the FIFO will drive | kind_w |
| h_o_cnt | DRAM reads in flight in rd_return = RDs in the data pipeline | kind_q |
| h_o_beat | the beat counter is the age of the oldest pending RD minus CL once its data has started | kind_q |
| h_o_gap | RDs in the pipeline are at least tCCD_S apart, each tied to the checker's newest RD on some bank | kind_q |
| h_o_fifo | in-flight + buffered responses <= the credits (8); the DRAM count equals the non-virtual entries; FIFO pointers match their counts | kind_q |
| h_o_order | virtual reads (forwarded / SLVERR) are never the oldest entry when a burst completes: at most c_0 ahead of the first DRAM read, at most c_m - c_(m-1) - 1 between two, at most the newest RD's age behind the last, at most CL + burst when no DRAM read is in flight (c_m = cycles until burst m completes) | kind_q |
| h_q_age | for each pair of queued entries the age matrix holds exactly one order, and the older has waited at least as long | kind_q, kind_c |
| h_q_kind | a valid read-queue entry is a read, a valid write-queue entry a write without error | kind_q, kind_c |
| h_q_uniq | two entries of one queue never share an unsaturated wait count (one enqueue per cycle) | kind_q, kind_c |
| h_q_trans | the age order is transitive (the scheduler finds the oldest with a linear scan) | kind_q, kind_c |
| h_s_open | per bank, the RTL's open flag equals the checker's open-bank shadow with the current bus command applied | kind_s |

How they were found: each started as a failed induction step whose start state was unreachable, for example a
virtual read queued ahead of a DRAM read whose data was due sooner than the virtual entries could drain, an age matrix
with a cycle, or a write-queue entry flagged as a read. The helper states why that state cannot be reached.

## Negative control

Stage 7 mutants applied to the proof copy of the RTL (`MUT=<n> scripts/formal.sh bmc`). Each gives a counterexample
from reset, so the properties and the environment can fail; a vacuous setup would pass them.

| Mutant | Change | Property that fails | Step | Run |
|---|---|---|---|---|
| M01 | tRCD off by one (RD one cycle early) | T02 | 12 | `MUT=1 BMC_DEPTH=16`, all assertions, 8 s |
| M24 | same-ID read order not enforced | C05 | 11 | `MUT=24 BMC_DEPTH=16`, all assertions, 8 s |
| M06 | starvation cap ignored | C02 | 11 | `MUT=6 BMC_DEPTH=20`, all assertions, 8 s |
| M21 | urgent refresh does not hold requests back | C06 | 25 | `MUT=21 BMC_DEPTH=30 BMC_KEEP='*u_cchk.a_C06'`, 20 s |

M21 needs the refresh interval to pass first (tREFI = 16 after init), so its trace is longer. With every assertion
kept, Yices needed about 6 minutes per step beyond step 20 on this machine; keeping only C06 found it in 20 s.
The k-induction jobs alone are not a negative control: on M01, `kind_t` fails its induction step on a helper
(h_t_bank no longer holds), but its 4-step base case is too short to reach a RD, so that is not a trace from reset.

## Covers

`cover` job: smtbmc + Yices, depth 30 from reset, assertions removed (the proof jobs cover them), 497 s. A cover
reached means a trace exists in which the event happens, so the environment does not rule it out.

| Spec 8 cover | Event | Reached at step |
|---|---|---|
| c_hit | a request served as a row hit | 11 |
| c_conflict | a request served after a row conflict (PRE then ACT) | 17 |
| c_ref_active | REF issued with requests queued | 25 |
| c_cap_fires | a request served by the starvation cap | 11 |
| c_drain | write-drain mode entered | 10 |
| c_fwd | a read answered from the write buffer | 10 |

Checker covers (each rule's "tight" cover: the rule binds with zero slack, or the controller event happens): 42 of
51 reached (48 of 57 with the spec covers), among them every T rule up to T28 except T23, every D rule, S01-S03, S05, S06, C02, C03, C04, C05, C06,
C08 and C09. Not reached at depth 30, each explained:

| Cover | Why |
|---|---|
| C01 (debt at the limit) | 8 postponed intervals of tREFI = 16 cycles need more than 128 cycles. The bound itself is proved (kind_r). |
| T29 (command exactly tRFC after REF) | the first REF comes at step 25 (init + tREFI), so tRFC = 5 ends at the depth limit. Reached in simulation on all three profiles (docs/sva_report.md). |
| T23 (ACT exactly tRPab after PREA) | unreachable by design: a PREA is always followed by its REF (D12, BUG-002), as in simulation. |
| C07, S04, T30-T33 | per-bank refresh rules: per-bank refresh is off in this configuration. |

## Findings

- **C02 checker, saturated wait counters.** The checker takes "the oldest" from the wait counters. They saturate
  (65535 in the device profiles, 255 here), and two saturated entries cannot be ordered by them: the checker broke
  the tie by index while the scheduler, using the age matrix, could rightly pick the other entry. That is a false
  failure after a request has stalled 2^WAIT_W - 1 cycles (only with the response port held off that long), so no
  simulation reached it. Found while setting up the C02 proof. Fixed in the checker: once the oldest has
  saturated, any saturated entry counts as the oldest (docs/sva_checker.md). Not an RTL bug.
- **No RTL bug found by the proofs.** Every failed induction step was traced to an unreachable start state and
  closed with a helper invariant; none was a reachable violation.
- **Liveness is not proved** (see the table): the wait bound needs a ranking argument over the whole queue that
  neither PDR nor plain k-induction found within this machine's limits. What stands instead: C02 is proved
  unbounded (once the cap fires only the oldest is served), and the starvation tests in simulation measured the
  wait with the cap on (Stage 4: 335 / 370 / 310 cycles for a cap of 256 on DDR4 / LPDDR4 / HBM2).

## Notes from arXiv 2209.14021

Steiner et al. (MEMSYS 2022, arXiv 2209.14021) generate SVA from a DRAMml model of the standard, written as a
timed Petri net:
- Places are token counters (bank states); a place -> transition arc becomes an implication, an inhibitor arc a
  negation.
- A timing arc A -> C with value t becomes `(cmd == A) |-> not ##[1:t-1] (cmd == C)`, the form `dram_timing_checker`
  uses (one property per rule, minimum gap from a "cycles since" counter). tFAW, a window over four ACTs, needs timed
  tokens; this checker keeps the last four ACT times.
- They prove with OneSpin 360 DV, a commercial tool. Here SymbiYosys with k-induction needs hand-written helper
  invariants instead, linking each timing counter in the RTL to the checker's counter for the same gap.
- Their performance check reruns each property with the timing value + 1 to show the controller is not slower than
  needed. The minimum-gap covers in dram_timing_checker (Stage 5) play that role here, in simulation and in the
  cover job.
