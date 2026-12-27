# dram-controller-dv

`mc_lite` is a small DRAM memory controller in SystemVerilog with **DDR4-, LPDDR4- and HBM2-style timing**. It
has an AXI4 slave port for data and an APB3 port for configuration, per-bank state machines, an FR-FCFS
scheduler with a starvation cap, open, closed and adaptive page policies, bank-group-aware timing, a write
buffer with read-after-write forwarding, and refresh postponement (per-bank refresh on LPDDR4).

The controller is checked six ways:
- a timing-accurate DRAM model behind it, in every simulation;
- a bindable SVA checker, with one assertion per timing, protocol and controller rule;
- a UVM environment with AXI4 and APB agents, a scoreboard and functional coverage;
- SymbiYosys proofs of the rules;
- mutation testing of the whole verification suite;
- a performance study cross-checked against Ramulator 2.1.

All the tools are open source. The flow runs natively on Windows, with Ramulator in Docker under WSL.

![Bandwidth by policy](perf/plots/bandwidth_by_policy.png)

## Results

Every number below comes from a committed script and links to its report.

| Area | Result | Report |
|---|---|---|
| Design | 2,451 lines of RTL in 16 files (337 of them generated from `cfg/*.yaml`). Three timing profiles: DDR4-2400R (16 banks in 4 groups), LPDDR4-3200 (8 banks, per-bank refresh) and HBM2 (one pseudo-channel, 16 banks in 4 groups). 16-entry read and write queues | [rtl_design.md](docs/rtl_design.md), [timing_table.md](docs/timing_table.md) |
| Rules | 52 numbered rules: 34 timing (T), 6 command-state (S), 3 data-bus (D), 9 controller (C) | [timing_rules.md](docs/timing_rules.md) |
| UVM regression | 17 tests, 161 runs on the three profiles, **161/161** met their expectation. 5.23 million clock cycles simulated | [regression_results.md](docs/regression_results.md) |
| Functional coverage | **282/282 bins hit or explained** on each profile. Every unreachable bin is listed with its reason (for example, no bank groups on LPDDR4) | [coverage_report.md](docs/coverage_report.md) |
| Assertions | 51 assertions with matching covers: 44 on the DRAM bus, 7 on the controller (T34 is checked by T29). **0 failures** in 306 bench runs and in the UVM regression | [sva_checker.md](docs/sva_checker.md), [sva_report.md](docs/sva_report.md) |
| Formal | Every rule assertion **proved unbounded** (k-induction and ABC PDR) on a reduced configuration. C07 holds only vacuously there, because per-bank refresh is off. The request-waiting-time (liveness) bound was **not proved** | [formal_report.md](docs/formal_report.md) |
| Mutation | **33/33** injected RTL bugs killed: 22 by assertions, 11 only by the simulation checkers. 4 new controller rules were added to kill the first run's survivors | [mutation_report.md](docs/mutation_report.md) |
| Bugs found in own RTL | 2, both root-caused and fixed: request age wrapping under long waits (BUG-001), and an early refresh dropped after it had closed every bank (BUG-002) | [bug_log.md](docs/bug_log.md) |
| FR-FCFS vs FCFS | DDR4: 4.7–5.0× the bandwidth on random, strided, mixed and hot traffic. Row-hit rate +23.7 points on mixed and +16.9 on hot traffic (RoBaCo mapping) | [perf_report.md](docs/perf_report.md) §2 |
| XOR bank mapping | DDR4 bandwidth 8.6× on the strided pattern (59.9 % vs 7.0 % of peak) and 1.5× on sequential; 0.81× on hot-page traffic | [perf_report.md](docs/perf_report.md) §2 |
| Latency | Light load: the closed-form row-hit, row-miss and row-conflict latencies plus a fixed 7–11-cycle pipeline. p99 is set by tRFC (334–438 cycles) | [perf_report.md](docs/perf_report.md) §5 |
| Ramulator 2.1 cross-check | Row-hit rate within 2.3 points (RoBaCo). Bandwidth within 0.2 points where DRAM timing alone sets it (DDR4 sequential and strided). Larger gaps, up to 14.9 points, are each traced to a design difference by changing one factor | [perf_report.md](docs/perf_report.md) §6 |

![mc_lite against Ramulator](perf/plots/ramulator_crosscheck.png)

### What the verification found

- **Request age wrapped under long waits (BUG-001).** The starvation test on HBM2 waited 602 cycles against a
  256-cycle cap. Arrival order came from a 7-bit sequence number. That is safe only while fewer than 64
  requests *arrive* during one request's wait, and on HBM2 more did. The fix is an age matrix, exact for any
  wait.
- **An early refresh was dropped after closing every bank (BUG-002).** No assertion fired: every command was
  legal. The UVM ping-pong test counted 59 row conflicts where 64 were expected, and the DRAM bus showed 5 PREA
  for 1 REF. The fix: once a refresh has spent its PREA, it always runs to completion.
- **The first mutation run killed only 29 of 33 mutants.** The four survivors exposed rules no checker held,
  such as "urgent refresh holds requests back" and "row hits are picked before ACT/PRE". Each became a new
  assertion (C06–C09).
- **The starvation cap as built collapses when the controller is saturated** (finding F1). Once the oldest
  request passes the cap, the controller serves one request at a time. Under overload it never leaves that
  mode. DDR4 random bandwidth: 11.4 % of peak, against 48.5 % with the cap off. An "oldest-first" variant
  keeps the same starvation bound without the collapse. The design was left as specified, and the variant is
  measured in the report.
- **Ramulator 2.1's read/write trace frontend leaves every request's address at −1.** This makes its
  controller coalesce writes and forward reads that it shouldn't. The cross-check uses the load/store frontend
  instead.

Open findings F2–F6 (rows activated and closed unused under mixed traffic, the ROW_HIT counter's definition,
read-return credits on HBM2, the cost of per-ID ordering, and the 64-bit AXI port) are measured and explained
in [perf_report.md](docs/perf_report.md). They are left as findings.

## Scope and limits

- **DDR4-, LPDDR4- and HBM2-*style* timing**: a subset of public JEDEC rules, with the values taken from
  simulator configurations (sources for every value in `cfg/*.yaml`). This is **not** a JEDEC-compliant
  controller.
- **No PHY, no DFI, no training, no power-down or self-refresh, no ECC, no silicon.** The DRAM is a behavioural
  model on the command bus.
- **One rank.** HBM2 is a single pseudo-channel. Refresh can be postponed (up to 8) but not pulled in early.
  Initialization is a short MRS sequence, not the full JEDEC sequence.
- **The AXI port is 64 bits wide,** so it caps DDR4 and HBM2 at 50 % of DRAM peak for read-only traffic. The
  performance study also uses a wide-port build to measure the scheduler without that cap.
- **Formal proofs use a reduced configuration**: 2 bank groups × 2 banks, 4 rows, 4-entry queues. The
  liveness bound is not proved; only simulation checks it.
- **LPDDR4 is not cross-checked**: Ramulator 2.1 has no LPDDR4 model. Its numbers rest on the DRAM model's
  timing checks and the closed-form latencies.
- The AXI and APB agents are extended from the author's earlier AXI-to-APB bridge verification project.

## Layout

| Path | Contents |
|---|---|
| `cfg/` | timing profiles (YAML, a source for every value) and the generated JSON |
| `rtl/` | the controller; `mc_cfg_pkg.sv` is generated by `scripts/gen_cfg.py` |
| `tb/model/` | the timing-accurate DRAM model and its self-test |
| `tb/sva/` | the DRAM-bus and controller checkers, bound into every `mc_core` |
| `tb/stage2/`, `tb/stage4/` | directed and random benches for `mc_core` and `mc_lite` |
| `tb/uvm/` | UVM environment: agents, register model, scoreboard, coverage, 17 tests |
| `tb/perf/` | trace-replay bench for the performance study |
| `formal/` | SymbiYosys harness and jobs |
| `mutants/` | mutation runner and the 33 mutant patches |
| `perf/` | trace generator, study runner, Ramulator replay, analysis, plots |
| `docs/` | rule list, register map, design decisions, one report per verification method |

## How to run (Windows)

**Prerequisites:**
- [OSS CAD Suite](https://github.com/YosysHQ/oss-cad-suite-build), which provides Verilator, Yosys with
  yosys-slang, SymbiYosys and the solvers;
- the Accellera UVM 2020.3.2 single-file no-DPI build that ships in Verilator's test tree;
- GCC 13 and GNU make (e.g. from scoop);
- Python 3.13;
- for the Ramulator cross-check only: WSL Ubuntu with Docker.

Versions and every setup quirk are listed in [docs/env.md](docs/env.md). Tool locations default to
`%USERPROFILE%\dv-tools\...`; `scripts/env.sh` lists the variables that override them.

```powershell
py -3.13 -m venv .venv; .\.venv\Scripts\pip install -r requirements.txt
. .\scripts\env.ps1                  # junction (no apostrophe in the path), PATH, venv
```

```bash
cd ~/dv-tools/dram-controller-dv     # always from the junction
scripts/check_all.sh                 # every gate except UVM, about 40 minutes
scripts/check_all.sh full            # + UVM builds, the 161-run regression and coverage, about 2.5 h
```

Each UVM build needs about 1.8 GB of free memory; with less, the builds run several times slower.
Mutation testing (about 70 minutes) and the performance study (about 90 minutes) run separately. The usage
is at the top of `mutants/mutants.py` and in [perf_report.md](docs/perf_report.md) ("Reproduce").

Single runs:

| Command | What it does |
|---|---|
| `scripts/run_lite.sh DDR4 +SEED=1 +N=1500 +XOR` | `mc_lite` + DRAM model + checkers, random traffic |
| `scripts/uvm_build.sh DDR4`, then `scripts/uvm_run.sh DDR4 mc_random_test 1 +RANDCFG` | one UVM test |
| `scripts/formal.sh kind_t` | one proof job (`bmc prove cover live prog kind_t kind_r kind_w kind_q kind_c kind_s`) |
| `scripts/run_perf.sh DDR4 perf/traces/DDR4_rand.trace <outdir>` | one trace replay |

## License

MIT, see [LICENSE](LICENSE).
