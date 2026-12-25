# UVM environment (Stage 6)

The UVM testbench for `mc_lite`: UVM 2020.3.2 (no-DPI) on Verilator 5.055, one build per profile, every test
run from that binary. Results: [regression_results.md](regression_results.md) and
[coverage_report.md](coverage_report.md), both generated.

```
scripts/uvm_build.sh DDR4|LPDDR4|HBM2         build (about 20 min per profile on this host, -O0)
scripts/uvm_run.sh <profile> <test> [seed] [+plusargs]
python scripts/uvm_regress.py [--profiles ...] [--jobs N]   -> docs/regression_results.md
python scripts/cov_report.py                                 -> docs/coverage_report.md
```

## Structure and reuse

| Component | File | Source |
|---|---|---|
| AXI4 master agent | `tb/uvm/axi/` | **Extended from the MooresLab bridge's AXI4-Lite agent.** Kept: one driver process per channel, the reset generation counter, the handshake and response watchdogs, random READY back-pressure, random payload while VALID is low, a monitor that rebuilds transactions from the pins only. New: IDs and up to 32 outstanding transactions with responses matched per ID in order, bursts (W beats with WLAST, R beats until RLAST), unsupported shapes for the SLVERR path, long READY stalls, and protocol checks on the slave's outputs (R/B stable while waiting, RLAST on the right beat, no orphan response, no B before the last W beat). |
| APB agent | `tb/uvm/apb/` | **Adapted from the bridge.** The bridge's APB agent was a slave behind the bridge; here it is a master. Kept: the transfer item observed from the pins, the monitor's phase reconstruction, the adapter pattern (PSLVERR -> `UVM_NOT_OK`, so a refused write never updates the mirror). |
| Register model | `tb/uvm/ral/mc_ral_pkg.sv` | **New register map, generated** by `scripts/gen_ral.py` from the same `TIMING` list as the RTL's `timing_t` and its APB decode, so the model cannot drift from the RTL. Reset values refer to `mc_cfg_pkg`, so one file serves all profiles. |
| DRAM command monitor | `tb/uvm/env/mc_dram_mon.svh` | New. Command bus -> transactions; keeps the open row per bank so a CAS carries its row; classifies each CAS as hit / miss / conflict from the bus alone. |
| DRAM model | `tb/model/dram_model.sv` | Stage 3, unchanged, behind the DUT. Its violations become `UVM_ERROR [DRAM-MODEL]` as they happen. |
| Assertions | `tb/sva/` | Stage 5, bound into `mc_core`. Failures become `UVM_ERROR [SVA]`. |
| Reference model + scoreboard | `tb/uvm/env/mc_scoreboard.svh` | **Adapted from the bridge's scoreboard** (requirement-tagged errors, a check per response, completion timeout, nothing left open at the end); the data model is new (below). |
| Register checker | `tb/uvm/env/mc_reg_sb.svh` | New. Its own copy of the register file, written from `docs/regmap.md`: a second prediction next to the RAL mirror. |
| Performance monitor | `tb/uvm/env/mc_perf_mon.svh` | New. Read-latency histogram, bandwidth, bus hit rate; a `PERF` line per run and a CSV per run (`+PERF_CSV`) for the Stage 9 study. |
| Coverage | `tb/uvm/env/mc_coverage.svh` | New, one covergroup per bullet of the spec 6 coverage plan. |
| Regression | `scripts/uvm_regress.py`, `tb/uvm/testlist.txt` | **Adapted from the bridge's `regress.py`** (test list with seeds and expectations, strict verdicts, GREEN / RED summary). |

`tb/uvm/mc_tb_pkg.sv` holds what the packages share, including the address map written again from the
document (D1), not from the RTL: the scoreboard decodes every request itself and checks that each CAS on the
DRAM bus goes to that bank, row and column (`SB-CAS-MAP`), which is an independent check of `addr_map.sv`.

## Reference model

"Flat memory, last write wins" is exact only when requests are one at a time. With posted writes and many
outstanding requests the controller may legally return different values for the same stimulus, so the
model says what it may return. Writes to one address enter the write buffer in AW order and a read sees
exactly the writes older than it (D15). A read therefore returns

- **base**: every write whose B handshake came before the read's AR handshake (certainly older), plus
- **a prefix** of the later writes to that address, in AW order, whose data were complete before the
  read's last R beat (only these can be in the write buffer when the read is scheduled).

The read must match one prefix on every byte the model knows. Unwritten memory reads as all ones (the DRAM
model's value). After a reset in the middle of traffic, the addresses written since the controller was last
idle are unknown until written again (a posted write may or may not have reached the DRAM). Writes are
folded into the base once no open read can still be older than them, so the history stays short.

The model is strict where the design is: a read that returns a write younger than itself, or skips an older
one, or mixes bytes of two writes in a way no prefix gives, fails `SB-DATA`.

## Checks

| Tag | Checker | What |
|---|---|---|
| SB-DATA | scoreboard | read data = base + a prefix of in-flight writes |
| SB-RRESP / SB-BRESP | scoreboard | OKAY for supported requests; SLVERR (and zero read data, LEN + 1 beats) for unsupported ones (D19) |
| SB-LATENCY / SB-INCOMPLETE | scoreboard | every request answered within 50 000 cycles; nothing open at the end |
| SB-CAS-MAP | scoreboard | every CAS matches an outstanding request decoded by the testbench's address map; unsupported requests never reach the DRAM |
| SB-CAS-LEFT | scoreboard | at the end every write issued its CAS, and the reads that did not are exactly the forwarded ones (RAW_FORWARDS) |
| REG-ERR / REG-DATA | register checker | PSLVERR exactly per D22; read data of ID and every writable register |
| REG-STATUS | register checker | STATUS = the controller state in the same cycle, error bits 0 |
| REG-IDLE | register checker | `idle` is never 1 while an AXI transaction is between its address handshake and its response (D23) |
| CNT | base test | at the end: RD/WR_COUNT = supported requests seen on the bus; HIT + MISS + CONFLICT = reads - forwarded + writes; REF_COUNT = refreshes on the bus; RD_LAT_SUM = the sum of read latencies measured on the bus (D21, exact) |
| AXI-* / APB-STABLE | monitors | protocol rules on the DUT's outputs |
| DRAM-MODEL, SVA | environment | the Stage 3 model and the Stage 5 assertions, live |
| SCHED-FCFS | environment | in FCFS mode no request leaves a queue while an older one is queued (D11) |

Same-ID ordering needs no separate check: the monitor matches responses to requests per ID in order, which
is the AXI rule, so a reordering shows up as a data or response mismatch.

**Negative control.** `+SB_INJECT=data` flips one bit of one read's data and `+SB_INJECT=drop` loses one write
CAS observation. The regression runs both as `expect=fail` entries that must fail and report `SB-DATA` and
`SB-CAS-LEFT`; the assertions and the DRAM model have their own negative controls (Stages 3 and 5).

## Tests

| Test | Spec 6 item | What it does, beyond the checks every test gets |
|---|---|---|
| mc_init_test | reset / init | reset values (hw_reset), traffic, a reset with traffic in flight, init again, reset values again, traffic |
| mc_reg_test | register read/write and errors | every writable register with random legal values and a mirror check, every register read, every refusal (unmapped, unaligned, read-only, unusable values), REFPB_EN per profile, CNT_CTRL clear |
| mc_reg_busy_test | PSLVERR writing timing while busy | CTRL and all 22 timing registers written while traffic is outstanding: refused, value unchanged; accepted once idle |
| mc_single_test | single read and write | one write and read-back per bank, a partial-strobe merge, a read of unwritten memory |
| mc_row_hit_test | row-hit stream | every column of one row, written and read twice; requires >= 80 % row hits |
| mc_row_conflict_test | row-conflict ping-pong | two rows of one bank alternately, one at a time; requires >= 60 of 64 conflicts |
| mc_bg_interleave_test | bank-group interleave | a sequential stream in the BG-XOR map; requires most CAS pairs to change bank group |
| mc_tfaw_test | tFAW stress | closed page, a new row in every bank round-robin: ACT-bound, tRRD and tFAW at their limits |
| mc_refresh_load_test | refresh under load | open-row streams over 4 refresh intervals; refreshes issued >= intervals - 8 |
| mc_refresh_postpone_test | refresh postponement limit | short tREFI under saturating traffic: the debt reaches exactly 8 (forced refresh); with +NOPOSTPONE it stays <= 1 |
| mc_starve_test | starvation (cap on and off) | a row-miss read behind a stream of row hits: latency < cap + 200 with the cap, starved without it |
| mc_write_drain_test | write drain | writes queued behind slow reads past the high watermark: drain mode entered and left, all data read back |
| mc_raw_test | read-after-write | read/write chains on 4 addresses, full and partial strobes, no waiting for B: forwarding and ordering through the prefix model |
| mc_err_test | (AXI subset, D19) | every unsupported shape as reads and writes, mixed with supported traffic |
| mc_random_test | random mixed traffic, multiple IDs | constrained-random traffic, 16 IDs, 3 % unsupported, random back-pressure and (+RANDCFG) a random legal configuration |
| mc_backpressure_test | (read-return credits, D9) | READY stalls of 300 cycles |
| mc_xcheck_test | X-check | 2-state form (below) |
| every test, 3 builds | each profile | DDR4, LPDDR4, HBM2 (one pseudo-channel) |

**X-check on a 2-state simulator.** Verilator has no X. The build uses `--x-initial unique --x-assign unique`
and the regression runs `mc_xcheck_test` with `+verilator+rand+reset+2`, so every register without a reset
starts at a random value; the agents drive random payload whenever VALID or PSEL is low. The test checks that
the DRAM bus stays NOP and the response VALIDs low during reset, then runs traffic with every check: a
dependence on an unreset flop or on idle-bus payload shows up as a mismatch. This is weaker than a 4-state
X-propagation check (it samples a few random states, it does not prove X-safety), and is stated as such.

## Coverage

One covergroup per bullet of the spec 6 plan: command type x bank state (legal pairs only; illegal pairs are
assertion territory and are folded into an ignored value in code, never `illegal_bins`, which would end the
run); access case x page policy and x scheduler; refresh debt at issue (1 = on time ... 8 = forced) x mode,
postponement depth, refresh closing open rows with traffic waiting; scheduler events (served out of arrival
order, served by the cap, head-of-line entered); write buffer (drain entered / left, at the high watermark,
forwarded, read saw an in-flight write); every timing rule met at exactly its minimum gap (from the Stage 5
checker; T15 is "tFAW window full"); turnarounds RD->WR and WR->RD in the same and different bank groups;
every register read, every writable register written, every idle-only register refused while busy, every
refusal kind; AXI kind x supported/unsupported class, kind x ID, outstanding depth.

`scripts/cov_report.py` merges the passing runs per profile and fails if a bin is neither hit nor explained,
or if an explanation names a bin that was hit.

## Results

Full regression, all three profiles from one invocation: 161 runs (53 DDR4, 55 LPDDR4, 53 HBM2), every run
meeting its expectation; see [regression_results.md](regression_results.md). The two `expect=fail` rows are
the scoreboard's negative control: `+SB_INJECT=data` (one flipped read bit) must fail with SB-DATA, and
`+SB_INJECT=drop` (one write CAS hidden from the scoreboard) with SB-CAS-LEFT. Both do, on every profile.

Functional coverage: 282 of 282 bins hit or explained on each profile
([coverage_report.md](coverage_report.md)). The explained bins are all structural: no per-bank refresh on
DDR4 and HBM2, no bank groups on LPDDR4, tFAW unable to bind on HBM2, and the refresh-boundary gaps T23,
T25 and T27 that the refresh design keeps above their minimum.

## Findings

| What | Found by | Outcome |
|---|---|---|
| An opportunistic refresh closed every bank with PREA, then was dropped when a request arrived; the request became a row miss and the refresh was still owed | `mc_row_conflict_test` on LPDDR4 (59 of 64 conflicts), DRAM bus showing 5 PREA and 1 REF | RTL bug, fixed: [BUG-002](bug_log.md). It also explained why the Stage 5 cover T23 had been reached; T23 is unreachable after the fix |
| The starvation cap hands off from one starved request to the next under overload, losing bank parallelism | Stage 5 sweeps, confirmed here by the random tests' latency | Design kept as is (D14); the "oldest first" variant is measured in Stage 9 |
| The postponement test sized its traffic by request count; a high-throughput seed (HBM2 seed 2) finished before 8 intervals passed | regression (debt peaked at 7) | Bench fix: traffic now runs until the debt reaches 8, up to 4 x N requests |

Bench bugs fixed during bring-up (not RTL): a `disable fork` that also killed the feeder sequence, a throttle
loop that spun at zero simulation time and filled memory, analysis-port delivery order between the register
checker and coverage, and two same-edge races (STATUS.IDLE against an AXI handshake, bank state against
the command that changes it).
