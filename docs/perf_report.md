# Performance report (Stage 9)

What `mc_lite` achieves on five traffic patterns, how each policy changes it, and how it compares with
Ramulator 2.1 on the same traces. Every number here comes from a script: the runs from
`perf/run_study.py`, the tables from `perf/analyse.py`, which writes them to
[perf/results/tables.md](../perf/results/tables.md) (with more rows than are quoted here) and draws the charts
in [perf/plots/](../perf/plots/). 172 RTL runs and 24 Ramulator runs, all passing. Every RTL run has the
checking DRAM model behind the controller, and the model reported 0 timing violations in total.

## How it is measured

**Traces** (`perf/gen_traces.py`): 20,000 requests each, one request = one DRAM burst, AXI IDs random over 16
(P5), addresses in each profile's own physical space.

| Pattern | Requests |
|---|---|
| seq | reads, one sequential stream |
| rand | reads, uniform random over the whole address space |
| stride | reads, stride = one page x number of banks: every request a new row of the same bank under RoBaCo |
| mix | 70 % reads, 30 % writes, four sequential streams picked at random per request |
| hot | reads, 90 % to 8 hot pages (random burst within the page), 10 % uniform random |

The hot and mix patterns have their locality in address space: a "page" is a page under RoBaCo. Under BG-XOR
the same addresses spread over 16 banks (8 bursts per bank per page), so those traces lose most of their row
locality. That is a property of the mapping, and it is what the mapping comparison measures.

**Bench** (`tb/perf/tb_perf.sv`, `scripts/run_perf.sh`): `mc_lite` plus the DRAM model. Requests are issued in
trace order, at most one per cycle, each as soon as its address channel accepts it, so the controller's
back-pressure sets the rate (saturation). W beats come from a separate process, so writes do not hold up the
address stream; R and B are always ready. `+GAP=100` gives the light-load runs (one request at a time).

**Metrics.**
- Bandwidth: bursts served x burst bytes / cycles from the first request to the last response, as a % of the
  DRAM data bus peak (burst bytes / burst clocks: 16 B per cycle on DDR4 and HBM2, 4 B on LPDDR4).
- Read latency: AR handshake to the last R beat, per read; mean, p50, p99, max.
- Row-hit rate, two ways. The ROW_HIT counter (D20) calls a request a conflict if its next command was *ever*
  a PRE while it waited. The activation count, 1 - ACT / CAS, measures what the DRAM did. They differ a lot
  (see finding F3); the comparisons below use the activation count. It goes slightly negative when rows are
  opened and closed unused (finding F2) or closed by refresh.

**Builds.** The design as built has a 64-bit AXI port (P2). Two perf-only compile options, off by default and
not part of the design:
- `MC_AXI_WIDE`: the AXI data bus as wide as the DRAM moves per clock (16 B on DDR4 and HBM2), so the port is
  not the bottleneck;
- `CAP_OLDEST_FIRST`: the "oldest first" starvation cap (D14). Once the cap fires, the oldest request goes
  first when it can issue; otherwise other requests may issue, by the FR-FCFS order, if they do not touch its
  bank.

`MC_RFD=<n>` (read-return credits, default 8) is used only for one sensitivity run. The SVA checkers are not
bound in the perf build, because the oldest-first variant breaks C02 by design; the DRAM model still checks
every timing rule.

**Address mapping check.** `perf/mc_addr.py` mirrors `rtl/addr_map.sv` for the Ramulator replay. In 11 runs
that log every DRAM command (both mappings, all three profiles), its decoding of the trace was compared with
the CAS commands on the bus: every command matched.

## 1. The starvation cap at saturation

This is the main result. At saturation the cap as built takes away most of the bandwidth:

| DDR4, 64-bit port | seq | rand | stride | mix | hot |
|---|---|---|---|---|---|
| Bandwidth %, cap as built | 48.3 | 11.4 | 18.4 | 11.5 | 12.7 |
| Bandwidth %, cap off | 48.7 | 48.5 | 48.6 | 52.6 | 48.6 |
| Bandwidth %, oldest-first variant | 48.7 | 48.5 | 48.6 | 52.5 | 48.6 |
| p99 latency, cap as built / cap off | 265 / 215 | 1007 / 400 | 937 / 359 | 1319 / 618 | 969 / 391 |
| Requests served by the cap, as built / oldest-first | 171 / 138 | 19958 / 473 | 10672 / 196 | 19966 / 2961 | 19505 / 401 |

On every pattern except seq, almost every request is served in head-of-line mode (19,958 of 20,000 on rand).
This is the Stage 5 observation, now measured. Head-of-line mode serves one request at a time, with no bank
overlap. The queue is full, so the next oldest request is past the cap by the time the current one finishes,
and the controller never leaves that mode. Bandwidth falls to that of FCFS (11.4 % on rand, for both), and the
cap makes latency worse, not better: p99 is 2.1 to 2.6 times that with the cap off. The same holds on the wide
port (cap off / cap as built: 4.74x bandwidth on rand) and on the other profiles (LPDDR4 rand 12.6 % as built
against 42.0 % with the cap off; HBM2 6.4 % against 31.1 %).

The oldest-first variant matches the cap-off numbers within 1 point on every pattern, so it keeps the bank
parallelism. It still bounds starvation: on the Stage 4 starvation test (one read behind a stream of row hits
to its bank) its victim latency is 335 cycles on DDR4 and 310 on HBM2, the same as the cap as built, within
the test's bound of cap + 200 (`VARIANT=oldest scripts/run_lite.sh <P> +TEST=starve`). Its worst observed
latency in the study is within 2 % of the cap-off run's (max latency ratio 0.98x to 1.02x on the wide port).

![Read latency CDF](../perf/plots/latency_cdf_cap.png)

## 2. Policies, with the port and the cap out of the way

On the 64-bit port, with the cap off, every policy sits at about 48.6 % of DDR4 peak: that is the port
ceiling (below), so the policies cannot be told apart there. Sweep 3 uses the wide port with the cap off.
Each row changes one factor from the baseline (FR-FCFS, open page, BG-XOR, postponement on):

| DDR4, wide port, cap off: bandwidth % | seq | rand | stride | mix | hot |
|---|---|---|---|---|---|
| baseline | 99.3 | 54.0 | 59.9 | 53.7 | 61.3 |
| FCFS | 92.8 | 11.4 | 11.9 | 11.5 | 12.4 |
| closed page | 60.0 | 56.6 | 60.0 | 53.8 | 56.8 |
| adaptive page | 99.3 | 55.4 | 59.9 | 53.9 | 61.8 |
| RoBaCo mapping | 66.3 | 53.9 | 7.0 | 51.7 | 75.7 |
| no refresh postponement | 95.4 | 52.7 | 58.4 | 52.3 | 59.3 |

- **FR-FCFS against FCFS.** 4.7 to 5.0 times the bandwidth on rand, stride, mix and hot, and 1.07 times on seq.
  Most of the gain is bank parallelism, not row hits. This FCFS is strict head-of-line (D11), so it never
  overlaps two banks. The row-hit gain needs row locality. Under RoBaCo, FR-FCFS raises the activation-based
  hit rate by 23.7 points on mix and 16.9 points on hot (and bandwidth 2.90x and 3.83x). Under BG-XOR, whose
  traces have little locality left, the gain is +2.5 points on hot and -3.9 on mix (wasted activations, F2).
- **BG-XOR against RoBaCo.** 8.60x the bandwidth on stride (59.9 % against 7.0 %: RoBaCo sends every request to
  one bank) and 1.50x on seq (consecutive bursts alternate bank groups, so tCCD_S instead of tCCD_L). But 0.81x
  on hot: the mapping trades the locality of a page in address space for spread across banks.
- **Page policy.** Open page wins where there are hits (seq: 99.3 % against 60.0 %). Closed page wins slightly
  on random traffic (rand 56.6 % against 54.0 %), because no conflicting PRE sits on the critical path.
  Adaptive (close after 32 idle cycles) comes within 1.2 points of the better of the two on every pattern.
- **Refresh postponement.** 3 to 4 % more bandwidth, and much shorter latency tails. p99 on rand is 345 cycles
  with postponement against 597 without, because refreshes wait for gaps instead of interrupting a burst of
  traffic.

![Bandwidth by policy](../perf/plots/bandwidth_by_policy.png)

## 3. The AXI port (plan decision P2)

The 64-bit AXI port moves 8 B per cycle on R and on W, in parallel. DDR4's and HBM2's data buses move 16 B per
cycle, so for read-only traffic the port caps them at 50 % of DRAM peak, and at 71 % for the 70/30 mix. LPDDR4
moves 4 B per cycle, so the port is not its limit. Measured with the cap off: DDR4 48.5 to 48.7 % on read-only
traffic and 52.6 % on mix; LPDDR4 95.5 % on seq; HBM2 47.0 % on seq. With the wide port, DDR4 seq reaches
99.3 % of peak, so the controller itself can saturate the DDR4 bus.

## 4. Profiles

Baseline policy, 64-bit port, cap off (as built: see section 1):

| Profile | seq | rand | stride | mix | hot | Port ceiling (read-only) |
|---|---|---|---|---|---|---|
| DDR4-2400 | 48.7 | 48.5 | 48.6 | 52.6 | 48.6 | 50 % |
| LPDDR4-3200 | 95.5 | 42.0 | 47.2 | 49.7 | 50.4 | 100 % |
| HBM2 (one pseudo-channel) | 47.0 | 31.1 | 42.2 | 33.2 | 35.4 | 50 % |

LPDDR4 random traffic is limited by tRRD (16 clocks) and tFAW (64 for four ACTs): at most one ACT per 16
clocks, so 50 % of peak when every request needs an ACT. HBM2 reaches only 31 % on rand
even though its port ceiling is 50 %. Its burst takes 2 clocks against a row cycle of 48, so it needs far more
requests in flight than DDR4, and our 16-entry queue and 8 read credits do not provide them (section 6).
LPDDR4 per-bank refresh changes bandwidth by at most 2.2 points against all-bank refresh, and lowers seq p99
from 638 to 329 cycles (both with the cap as built).

## 5. Latency at light load

One request at a time, so latency = DRAM latency + the controller's own pipeline. The minimum, p50 and closed
form (docs/dram_notes.md; command to last data beat):

| Profile | hit: closed form / measured min | miss | conflict | measured - closed form |
|---|---|---|---|---|
| DDR4 | 20 / 31 | 36 / 47 | 52 / 63 | 11 |
| LPDDR4 | 40 / 47 | 69 / 76 | 96 / 103 | 7 |
| HBM2 | 16 / 23 | 30 / 37 | 44 / 51 | 7 |

The offset is the same for a hit, a miss and a conflict on each profile, so the measured latencies follow the
closed form exactly. The offset is 3 cycles plus one cycle per AXI beat (8 beats per burst on DDR4, 4 on the other
two), which is what a response that starts only once the whole burst is in the read-return buffer gives. A
response streamed as the data arrives would give a smaller offset on LPDDR4, whose burst (8 clocks) is longer
than its 4 AXI beats.
(Measured: hit = seq minimum, miss = rand minimum, conflict = rand p50; open page leaves rows open, so most
rand requests are conflicts.)

The tail is refresh. A read that arrives during a refresh waits for tRFC: the light-load maximum is 483 cycles
on DDR4 (tRFC 421), 395 on LPDDR4 (tRFC 288) and 400 on HBM2 (tRFC 350), and p99 is 334 to 438 cycles on
every profile and pattern.

## 6. Cross-check against Ramulator 2.1

**Setup** (`perf/ramulator/replay.py`, in the `mc-ramulator2:7bead6c` container). The same traces, decoded
with our mapping and re-encoded as the flat address that Ramulator's RoBaRaCoCh mapper decodes to the same
bank group, bank, row and column (`perf/mc_addr.py`). So both simulators see the same DRAM coordinates under
either of our mappings. Ramulator has the same DDR4-2400R and HBM2 2 Gb/s timing presets our profiles were
taken from (Stage 1). It is configured as close to `mc_lite` as it allows: GenericDDR (DDR4) or HBM12
controller, FR-FCFS, open page, all-bank refresh, 16-entry read and write buffers, write watermarks 0.25 /
0.75, frontend and memory at one clock (one request offered per cycle). The `mc_lite` side is the "matched"
build: wide port, cap off, no postponement (Ramulator has no cap and no postponement).

LPDDR4 is not cross-checked: Ramulator 2.1 has no LPDDR4 model (Stage 1). Its numbers rest on the DRAM model's
timing checks and the closed-form latencies above.

**Ramulator 2.1 limitation found and avoided.** Its ReadWriteTrace frontend takes DRAM coordinates directly,
but leaves each request's flat address at -1. The controller keys write coalescing and read forwarding on
that address, so with writes in a trace every write after the first is "coalesced" and every read
"forwarded" while any write is buffered. The replay uses the load/store frontend with unique flat addresses
instead. Every Ramulator run reported 0 forwarded reads and 0 coalesced writes.

**Results** (DDR4; HBM2 in tables.md):

| DDR4 | Map | seq | rand | stride | mix | hot |
|---|---|---|---|---|---|---|
| Row-hit % (activations), mc_lite / Ramulator | RoBaCo | 99.1 / 99.1 | 0 / 0 | 0 / 0 | 92.7 / 91.2 | 70.6 / 69.5 |
| Bandwidth %, mc_lite / Ramulator | RoBaCo | 64.4 / 64.6 | 52.5 / 58.5 | 6.9 / 7.0 | 50.6 / 54.2 | 73.4 / 82.5 |
| Bandwidth %, mc_lite / Ramulator | BG-XOR | 95.4 / 95.4 | 52.7 / 58.4 | 58.4 / 58.6 | 52.3 / 57.9 | 59.3 / 68.1 |
| Mean read latency, mc_lite / Ramulator | BG-XOR | 92.0 / 87.4 | 146.3 / 145.4 | 134.6 / 145.1 | 199.5 / 195.8 | 132.7 / 127.9 |

Row-hit rates agree within 2.3 points under RoBaCo and within 8.4 points everywhere (activation count, DDR4
and HBM2). Bandwidth agrees within 0.2 points on DDR4 seq and stride, where the DRAM timing alone sets the
rate. Mean latency agrees within 11 cycles on DDR4 BG-XOR. The largest bandwidth gap is 14.9 points (HBM2 hot).

![mc_lite against Ramulator](../perf/plots/ramulator_crosscheck.png)

**Each difference, and what explains it.** Where a cause was tested, the test changes one factor in the
matched run:

| Difference | Cause | Evidence |
|---|---|---|
| ROW_HIT counter 54.7 % against Ramulator 91.2 % (DDR4 RoBaCo mix) | definition (F3): Ramulator classifies a request at its first command; our counter marks it a conflict if it ever needed a PRE, even when another request later reopens its row | counted by activations, mc_lite is 92.7 %, against 91.2 % |
| HBM2 seq 79.2 % against 88.3 % | read-return credits (F4): 8 reads in flight over about 20 cycles of latency is about 8 x 32 B / 20 cycles = 12.8 B per cycle, 80 % of 16 | with 16 credits: 88.1 % against 88.3 % |
| rand 52.7 % against 58.4 % (DDR4); 30.4 % against 40.5 % (HBM2) | per-ID ordering (P5): a read waits for every older read of its ID, which hides queue entries from the scheduler | IDs round-robin instead of random: 56.4 % (DDR4) and 34.3 % (HBM2) |
| the rest of the rand gap, and hot | queue depth: Ramulator moves a request out of its read buffer once its row is activated, so 16 entries see further ahead than ours, which hold a request until its CAS | Ramulator with 4 / 8 / 16 / 32 entries: 43.5 / 54.7 / 58.4 / 58.6 % (DDR4 rand), 32.5 / 40.5 % with 8 / 16 (HBM2 rand); mc_lite with round-robin IDs (56.4 %, 34.3 %) falls between Ramulator's 8 and 16 |
| mix 52.3 % against 57.9 % (DDR4 BG-XOR) | wasted activations (F2) and per-ID ordering | 7.4 % of activations closed unused on this run (8.6 % on HBM2), against 0.1 % on read-only traces |
| HBM2 mix and hot (31.8 % / 34.4 % against 41.0 % / 48.9 %) | queue depth, per-ID ordering and wasted activations as above; possibly also Ramulator's separate row and column command buses for HBM2 (we have one command bus) | 16 credits change nothing here (31.8 %, 34.4 %); not separated further |
| refresh count, HBM2 (e.g. seq 12 against 22) | Ramulator refreshes and counts both pseudo-channels; we model one | refreshes per cycle: Ramulator 1.92 to 2.04 times ours on every HBM2 run |
| refresh count, DDR4 rand (16 against 14) | the same tREFI over a longer run (lower bandwidth) | refreshes per cycle: 0.97 to 1.02 times ours on every DDR4 run |
| mean latency | different end points: ours is AR handshake to the last AXI beat (+3 + AXI beats, section 5); Ramulator's is buffer entry to data | gaps of -11 to +20 cycles over all cross-check runs |
| injection | both closed loop at one request per cycle; Ramulator stops at the last request accepted, ours at the last response | at most 32 of 20,000 requests differ |
| write drain | matched watermarks (0.25 / 0.75 of 16); Ramulator also enters write mode whenever its read buffer is empty | inside the mix gap; not separated |

## Findings

- **F1. The starvation cap as built collapses at saturation** (section 1). Bandwidth falls to 11.4 to 18.4 % of
  DDR4 peak where it would be 48.5 to 52.6 % (64-bit port), and p99 latency rises 2.1 to 2.6x. The
  oldest-first variant removes the collapse (within 1 point of cap off) and keeps the starvation bound
  (starvation test 335 / 310 cycles, the same as as built). The design is unchanged (D14, decision of
  2026-12-24); adopting the variant would mean redefining C02 and re-proving it.
- **F2. Rows activated and closed unused under mixed reads and writes.** 7.4 % of activations on DDR4 BG-XOR
  mix and 8.6 % on HBM2 (cap off), against 0.1 % on read-only traffic (all closed by refresh). It happens
  only with both classes present. The likely mechanism, not traced cycle by cycle: a request activates its
  row, then its class is held back (a write when reads become eligible again, or a read when write drain
  starts). D13 counts only hits that may issue, to avoid a deadlock, so its row no longer holds back a PRE,
  and another request closes it. Consistent with this, the rows closed unused were used later by reads and
  writes about equally (765 and 722 on DDR4). Ramulator avoids the case by serving a request first once its
  row is activated. No timing rule is broken and no data is wrong; it costs bandwidth.
- **F3. The ROW_HIT counter's definition (D20) reports far fewer hits than the DRAM saw** under contention
  (54.7 % against 92.7 % by activations on RoBaCo mix). It is a valid "what the request met while waiting"
  measure, but it is not the common definition, so it cannot be compared with other simulators.
- **F4. Eight read-return credits limit HBM2 to about 80 % of peak** on streaming reads (79.2 %; 88.1 % with
  16). DDR4 needs fewer reads in flight (4-cycle bursts) and is not limited (95.4 %, equal to Ramulator).
- **F5. Per-ID ordering (P5) costs 3.7 to 3.9 points** on random reads with random IDs (DDR4 and HBM2).
- **F6. The 64-bit AXI port (P2) caps DDR4 and HBM2 at 50 % of DRAM peak** for read-only traffic. This was
  expected from P2, and is now measured.

## Reproduce

```
perf/gen_traces.py                 # 21 traces (5 patterns + 2 ID variants, x 3 profiles) into perf/traces/
perf/run_study.py --jobs 2         # all runs (about 90 minutes); --only <substr>, --skip-ramulator
perf/analyse.py                    # perf/results/tables.md, perf/plots/*.png, mapping check
perf/wasted_act.py <cmd.txt>       # rows closed unused, from a CMD=1 run's command log
VARIANT=oldest scripts/run_lite.sh DDR4 +TEST=starve
```

The Ramulator image is built once with `wsl -d Ubuntu -e bash perf/ramulator/build_image.sh`.
