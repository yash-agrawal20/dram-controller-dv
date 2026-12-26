# Implementation plan: `mc_lite` DRAM controller + DV (Windows-native)

Source spec: `../../Description/ddr_memory_controller_project.md`. This plan keeps the spec's scope and
turns it into gated stages. It reuses the setup that already works on this machine: the GLS project
(Windows-native, OSS CAD Suite) and the MooresLab bridge (Verilator UVM, RAL, SVA, mutation runner).

## Toolchain (checked 2026-12-22)

| Need | Tool | Status |
|---|---|---|
| RTL lint + sim + UVM | Verilator 5.055 + Accellera UVM 2020.3.2 (`%USERPROFILE%\dv-tools`) | installed, proven on the bridge |
| Formal | SymbiYosys + Yices / Boolector / Bitwuzla / ABC (OSS CAD Suite); Yosys front end = yosys-slang | installed, smoke proof passes |
| Waves | GTKWave / Surfer | installed |
| Python | 3.13 + numpy, pandas, matplotlib, pyyaml in a project `.venv` | installed |
| Perf cross-check | Ramulator 2.1 @ 7bead6c, unmodified, in Docker in WSL (`perf/ramulator/`) | built, example runs (R3 resolved) |
| Timing sources | Ramulator 2.1 (DDR4, HBM2), Ramulator 1 (LPDDR4-3200, not in Ramulator 2.1), DRAMSim3 (second opinion) | cloned to `dv-tools\perf-src` |
| Optional stretch | LiteDRAM (Python/Migen) | later |

Known hazards from earlier projects, handled the same way:
- **Apostrophe in `Winter'26`**: `scripts/env.ps1` makes a junction `C:\Users\yash2\dv-tools\dram-controller-dv`
  and every tool runs from it. Python uses the root variable + `abspath`, never `resolve()`.
- **Suite `bin`+`lib` first in PATH**, else z3 picks up the GCC 13 DLLs and `randomize()` returns 0.
- **RAM is 7.4 GB.** The UVM C++ build needs about 1.8 GB free: build with `-j1` and close the browser.
  Keep one UVM build per profile and reuse it across tests and seeds (plusargs, no rebuild).
- **Open-source Yosys does not parse concurrent SVA sequences** (`|-> ##1 ...[*N]` from the spec example).
  The checker therefore uses auxiliary counters + immediate assertions behind macros (decision P3), as the
  bridge checkers did, so one file serves Verilator and SymbiYosys.

## Architecture decisions to fix before RTL (P = plan-level; RTL-level ones become D1..Dn)

| # | Decision | Proposal | Why |
|---|---|---|---|
| P1 | How profiles are built | **Structure** (bank count, bank groups on/off, BL, data width, REFpb) = compile-time `PROFILE` parameter; **timing values** = APB registers whose reset values come from the profile. `cfg/*.yaml` -> `scripts/gen_cfg.py` -> `rtl/mc_cfg_pkg.sv` + RAL defaults + Ramulator config. | One source of truth for RTL, TB, formal and Ramulator; three builds of the same RTL. |
| P2 | Data path width | Controller 1:1 with the DRAM command clock; the data bus carries 2 x DQ bits per clock (DDR), so a burst takes BL/2 clocks: DDR4 x64 BL8 = 64 B in 4 clk, LPDDR4 x16 BL16 = 32 B in 8 clk, HBM2 one pseudo-channel x64 BL4 = 32 B in 2 clk. AXI data bus 64 bit, one AXI burst = one DRAM burst (8 or 4 beats). | Makes tCCD_S = BL/2 a real data-bus limit, not just a number. |
| P3 | SVA style | Aux code + immediate asserts + `cover` via macros (`MC_ASSERT`, `MC_COVER`), concurrent SVA only where Yosys is not needed. | Yosys compatibility (see above). |
| P4 | Timing tracker form | "Earliest-allowed" down-counters: per bank `{act, rdwr, pre}`, per rank `{act (tRRD_S/L), rd, wr (tCCD, tWTR, tRTW), any (tRFC)}`, plus a 4-entry ACT timestamp FIFO for tFAW. The scheduler asks `can_issue(cmd, bg, bank)` combinationally. | The structure Ramulator uses; small, easy to prove, and helper invariants are simple (counter <= its max). |
| P5 | AXI ordering under reordering | A queue entry is eligible only if no **older read with the same ID** is waiting (in-order within an ID, reordering across IDs). No reorder buffer. | Correct by construction, formal-friendly. The cost (no FR-FCFS gain within one ID) is measured in the perf study and is an interview answer (Q9). |
| P6 | Writes | Posted: B is returned when the write enters the write buffer. **Read-after-write forwarding** from the write buffer (youngest matching entry). | Better latency story; the "stale forward" mutant then has something to kill. |
| P7 | Timing registers while busy | Writable only when the controller is idle (queues empty, no CAS in flight); otherwise PSLVERR and no update. | Simple, and gives an assertion and a coverage bin. |
| P8 | Scope trims (state them in README) | 1 rank (rank field kept, width 1); HBM2 = one pseudo-channel; no PHY/DFI/training/power states; refresh pull-in not implemented (postpone only); init = short MRS/ZQ-delay sequence. | Keeps 60 h realistic; all are honest-scope lines. |
| P9 | One command per cycle | One command on the bus per clock; CAS gets priority over ACT/PRE only through scheduler order, not dual-issue. | DDR4 command bus rule. |
| P10 | Repo + attribution | Separate git repo `dram-controller-dv` (like `gls-scan-atpg`). Commits use your GitHub noreply email; no AI trailers or README mention, as for the GLS repo (confirm). | Matches the GLS publishing setup. |

## Block diagram (to draw in Stage 1, `docs/block_diagram.svg`)

```
 AXI4 slave ──► axi_fe ──► addr_map ──► cmd_queue (16, reads) ─┐
   (AR/AW/W)        │                    wbuf (16, hi/lo WM) ───┤
   (R/B) ◄── rd_return (ID tag, CL delay)◄──────┐               ▼
                                                │          scheduler (FCFS | FR-FCFS + starvation cap,
 APB3 slave ──► apb_regs (timing, policy,       │                     page policy, drain mode)
                 counters, init/refresh ctl)    │               │  can_issue?
                                                │       timing_tracker ◄── bank_fsm[N]  ◄── refresh (tREFI,
                                                │               │                            debt 0..8, REFpb)
                                                └──── DRAM cmd bus (cmd, bg, bank, row, col, wdata/wmask,
                                                                     rdata/rvalid)  ──► dram_model + checker
```

## Stages

Each stage ends with a "done when" gate. Nothing moves on until the gate passes. Hours follow the spec.

### Stage 1: Background, setup, spec (~10 h) - done 2026-12-22
- Read spec section 1 until the 15 interview questions can be answered without notes (`docs/dram_notes.md`).
- Repo skeleton (layout from spec section 11), `scripts/env.ps1` (junction + PATH + venv), `Makefile`
  or `scripts/run.py` with `sim / regress / formal / mutants / perf` targets.
- `cfg/ddr4_2400.yaml`, `cfg/lpddr4_3200.yaml`, `cfg/hbm2.yaml`: every parameter of spec 1.3 in clocks, each
  with its source (Micron datasheet table, Ramulator 2 preset or DRAMSim3 ini). Where sources disagree, note it.
- `scripts/gen_cfg.py` -> `mc_cfg_pkg.sv`, plus a check that tRC >= tRAS + tRP etc. (config sanity rules).
- Smoke tests from the junction path: UVM hello-world on Verilator (reuse the bridge build), `sby` on a
  2-line property, Ramulator 2 (or DRAMSim3) runs its own example trace.
- `docs/rtl_design.md` skeleton, the block diagram, the register map (`docs/regmap.md`).
- **Done when:** three YAML files generate a package that lints; the three smoke tests pass; P1-P10 confirmed.

### Stage 2: Core RTL, first half (~10 h)
Order chosen so each block is testable alone:
1. `addr_map.sv`: RoBaCo and BG-XOR mappings (register-selected), per profile field widths.
2. `bank_fsm.sv`: IDLE / ACTIVATING / ACTIVE(row) / PRECHARGING / REFRESHING, open-row register.
3. `timing_tracker.sv`: P4 counters, tFAW sliding window, bus turnaround, tRFC.
4. `refresh.sv`: tREFI counter, debt 0..8, postpone while busy, force at 8; REFpb mode for LPDDR4.
5. `scheduler.sv` with **FCFS only**, open-page only; `cmd_queue.sv` with age counters.
6. `mc_lite.sv` top with a stub front end (simple valid/ready request port) so the core runs before AXI.
- Lint clean (`verilator --lint-only -Wall`) **and** `yosys read_verilog -sv` clean, from day one.
- **Done when:** both linters are clean; a tiny directed SV bench (no UVM) does write-then-read on one bank.

### Stage 3: DRAM model + self-test (~6 h) - done 2026-12-23
- `tb/model/dram_model.sv`: sparse associative storage, per-bank state, illegal-command and timing checks
  that print rule, both commands and the cycle gap; read data at CL, write data at CWL.
- Directed self-test driving the model alone: one legal and one illegal sequence **per rule**; every illegal
  one must fire exactly its own error (negative control).
- **Done when:** self-test passes for all three profiles; each rule has a passing and a firing case.
- Result: 74 / 83 / 74 checks pass (DDR4 / LPDDR4 / HBM2); three planted model bugs each caught; the Stage 2
  sweep behind the model gives 39/39 with 0 violations. Details and the forced rule pairs in `docs/dram_model.md`.

### Stage 4: Full features (~10 h) - done 2026-12-23
- FR-FCFS with starvation cap N (register), closed-page (RDA/WRA) and optional adaptive close-after-K.
- `wbuf.sv`: write buffer with high/low watermarks, drain mode, RAW forwarding (P6).
- `axi_fe.sv` (4-bit IDs, posted B, P5 eligibility rule) and `rd_return.sv` (ID-tagged R path).
- `apb_regs.sv`: timing, policy, scheduler mode, refresh control, counters, PSLVERR rule (P7); init sequence.
- Tag every decision D1..Dn in RTL comments and `docs/rtl_design.md`.
- **Done when:** lint clean (both tools); the directed bench runs mixed reads/writes in all policy modes with the
  DRAM model reporting zero violations.
- Result: lint clean (top `mc_lite`); `scripts/sweep_lite.sh` 102/102 (10 policy configurations x 3 seeds x 3
  profiles, LPDDR4 per-bank refresh, starvation test cap on/off), 0 model violations; Stage 2 bench 57/57 behind
  the model. BUG-001 (arrival-order wrap) found by the starvation test and fixed with an age matrix (D4).
  Decisions D13-D24 in `docs/rtl_design.md`; register map final in `docs/regmap.md`.

### Stage 5: SVA timing checker (~5 h)
- `tb/sva/dram_timing_checker.sv`, bindable on the command bus: one assertion per rule (target 25-35),
  a cover per assertion, plus protocol rules (no RD/WR to a closed bank, no ACT to an open bank, nothing in tRFC).
- Negative control: replay the Stage 3 illegal sequences through the checker; each fires its own assertion.
- **Done when:** checker clean on the Stage 4 bench, every illegal sequence caught, every cover reached.
- Result: 44 command-bus rules + 3 controller rules, one assertion and one cover each (`tb/sva/`, bound into
  `mc_core`; `docs/sva_checker.md`). Negative control: the self-test's illegal sequences agree with the model on
  every case (75 / 84 / 75), and fault injection catches C01, C02, C05 (9/9). 0 failures in 306 bench runs
  (sweep_lite 132, Stage 2 bench 57 + 57). Covers: all reached or explained (`docs/sva_report.md`, generated).
  Found: a checker bug in C01 (fixed), and the cap's head-of-line cascade under overload (open for a decision).

### Stage 6: UVM environment + tests (~12 h)
- Copy the bridge's AXI4-Lite and APB agents, RAL, scoreboard skeleton and `regress.py` (path: the MooresLab
  submission folder, to be filled in). Extend the AXI agent: IDs, INCR bursts, many outstanding transactions.
- New: DRAM command monitor, reference model (flat memory, last write wins), scoreboard (data per address,
  per-ID order, completion timeout), perf monitor (latency histogram, bandwidth, row hits -> CSV), coverage
  (the spec 6 plan, one covergroup per bullet; guard illegal combos in code, Verilator stops on `illegal_bins`).
- 15-20 tests from spec section 6, random ones x 20 seeds, run for each profile.
- **Done when:** regression GREEN for DDR4 / LPDDR4 / HBM2; coverage report generated with every unreachable bin
  explained; bug log (`docs/bug_log.md`) started with every RTL bug found.
- **Result (2026-12-24):** GREEN, 161 runs over 17 tests (53 / 55 / 53 per profile); 282/282 bins hit or explained
  per profile; BUG-002 (refresh abandoned after its PREA) found and fixed, Stage 1-5 gates rerun on the fix.
  See `docs/uvm_env.md`.

### Stage 7: Mutation testing (~3 h)
- `mutants/mutants.py` (port of the bridge runner): ~25 mutants, the spec 7 list first.
- Kill matrix: by simulation, by assertions alone, equivalent (each explained). Regenerate `docs/mutation_report.md`.
- **Done when:** every non-equivalent mutant killed, or the test that should kill it is added.
- **Result (2026-12-25):** 33 mutants (the 11 from spec 7 first, then 22 more), 644 runs (DDR4 suite 20 runs,
  LPDDR4 6). First run: 29/33 killed; the 4 survivors (M20, M21, M25, M27) were checking gaps, closed by four
  new controller rules C06-C09 (two of them white-box). Rerun: **33/33 killed, 0 equivalent**; 22 with the SVA
  checkers among the killers, 11 by simulation checkers only. All earlier gates rerun with the new rules:
  sweep_lite 192/192, Stage 2 bench 57 + 57, UVM regression GREEN 161/161, coverage 282/282 per profile.
  See `docs/mutation_report.md`.

### Stage 8: Formal (~6 h)
- `formal/mc_core.sby`: scheduler + bank FSMs + timing tracker + refresh, reduced config (2 BG x 2 banks, small
  timing values, 4-entry queue), front end replaced by assumptions (any legal request).
- Prove: all checker assertions (k-induction, then ABC PDR), refresh debt <= 8, age <= N with the cap on;
  covers for hit, conflict, refresh-while-active, cap firing. List each helper invariant.
- Negative control: two mutants from Stage 7 give counterexamples.
- Skim arXiv 2209.14021 first for its rule encoding.
- **Done when:** `docs/formal_report.md` says per property: unbounded (which engine) or bounded to N.
- **Result (2026-12-25):** harness is `formal/fv_top.sv` + `formal/mc_formal.sby` (FORMAL profile, D25). Every
  rule unbounded: T01-T33, C01-C06, C08, C09, D01-D03, S01-S06 by k-induction (6 jobs, 25 helper invariants) or
  ABC PDR; C07 vacuous (per-bank refresh off). Liveness (age <= 200, and a 40-cycle progress lemma) **not
  proved**: PDR stalled at frames 50 / 42, below the depth a violation needs. Covers at depth 30: 48/57, all 6
  spec covers reached, the rest explained. Negative control: M01, M24, M06, M21 each give a BMC counterexample
  (steps 11-25). One checker fix (C02 at saturated waits). All earlier gates rerun: lint, smoke, sweep_lite
  192/192, Stage 2 bench 57 + 57, UVM regression GREEN 161/161, coverage 282/282 per profile.

### Stage 9: Performance study + cross-check (~6 h)
- `perf/gen_traces.py`: sequential, random, strided, 70/30 mix, hot rows; IDs spread over 16 (P5).
- Sweep one factor at a time from a baseline (DDR4, FR-FCFS, open page, XOR), plus the profile axis:
  row-hit rate, mean and p99 read latency, bandwidth as % of peak.
- Replay the same traces in Ramulator 2 with the same timings (generated by `gen_cfg.py`), queue depth 16,
  FR-FCFS, matching address mapping. Explain each gap (queue depth, refresh, drain policy, mapping, trace
  frontend / injection model).
- 2-3 plots for the README.
- **Done when:** `docs/perf_report.md` has every number from a script and each difference explained.
- **Result (2026-12-25):** trace-replay bench `tb/perf/tb_perf.sv`; `perf/gen_traces.py`, `run_study.py`,
  `analyse.py`; Ramulator replay `perf/ramulator/replay.py` (load/store frontend: its ReadWriteTrace leaves the
  flat address at -1, which breaks write coalescing and forwarding). 172 RTL runs (0 DRAM-model violations) and
  24 Ramulator runs; Python address mapping matched the RTL on 11 logged runs. Findings F1-F6 in the report:
  the cap as built collapses at saturation (DDR4 rand 11.4 % of peak against 48.5 % cap off; the oldest-first
  variant matches cap off and keeps the starvation bound); rows closed unused on mixed traffic (7.4 / 8.6 %);
  ROW_HIT counter definition (D20) not comparable; 8 read credits cap HBM2 at about 80 %; per-ID ordering
  costs about 4 points; the 64-bit port caps DDR4 / HBM2 at 50 %. Cross-check: hit rates within 2.3 points
  under RoBaCo, bandwidth within 0.2 on DDR4 seq / stride; every gap explained or bounded. Perf-only build
  options D26. Lint, smoke and the earlier sweeps rerun.

### Stage 10: Close-out (~4 h)
- README with the numbers table (spec 12), run instructions, honest scope (spec 15); clean-checkout regression.
- Interview-prep PDF, same format as the GLS one.
- Stretch (pick at most one, only after this): LiteDRAM cross-check is the most valuable for the story.

## Risks

| # | Risk | Plan |
|---|---|---|
| R1 | Yosys SV subset rejects RTL constructs (interfaces, some package use) | **Resolved in Stage 1:** plain `read_verilog` rejects an in-module `import`; use yosys-slang (`read_slang`), as the bridge did. Still no interfaces in RTL; slang read stays in every lint gate. |
| R2 | UVM builds run out of memory | `-j1`, one build per profile, tests chosen by plusarg. |
| R3 | Ramulator 2 needs a C++20 compiler; WSL has no gcc/sudo | **Resolved in Stage 1:** the MinGW build needs source patches (missing `<cstdint>`, `filesystem::path` to `string`), so Ramulator 2.1 runs unmodified in Docker in WSL. Ramulator 2.1 has no LPDDR4: the LPDDR4 cross-check uses Ramulator 1 or DRAMSim3 (decided in Stage 9). |
| R4 | Induction does not close on the timing proofs | Helper invariants on counters; PDR; otherwise report as bounded (honesty rule). |
| R5 | HBM2 numbers differ across sources | Pick one source (Ramulator 2 preset), cite it, note others. |
| R6 | Perf sweep too slow under UVM | Traces sized to finish in minutes; full factorial avoided. |

## First step

Confirm P1-P10, then Stage 1: create the repo, `env.ps1`, the three YAML files with sources, and the smoke tests.
