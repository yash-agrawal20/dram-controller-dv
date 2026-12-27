# DRAM notes (Stage 1 reading)

Working notes for spec section 1, with this project's own numbers. All figures come from
`cfg/generated/*.json` (generated from `cfg/*.yaml`). The aim is to answer the 15 review questions in
section 14 of the specification, which is not included in this repo.

## 1. Organisation

Channel -> rank -> bank group -> bank -> row -> column. Each bank has one **row buffer** (sense amps):
- **ACT** copies one row into the bank's row buffer and opens it.
- **RD/WR** move one burst between the row buffer and the data bus.
- **PRE** writes the row back and closes the bank. Only then can the bank open another row.

| | DDR4-2400 | LPDDR4-3200 | HBM2 (1 pseudo-channel) |
|---|---|---|---|
| tCK | 0.833 ns | 0.625 ns | 1.0 ns |
| Data width | 64 bit | 16 bit | 64 bit |
| BL / clocks per burst | 8 / 4 | 16 / 8 | 4 / 2 |
| Bytes per burst | 64 | 32 | 32 |
| Banks | 4 BG x 4 | 8 (no BG) | 4 BG x 4 |
| Page (row) size | 8 KB (8 devices x 1 KB) | 2 KB | 1 KB |
| Peak bandwidth | 19.2 GB/s | 6.4 GB/s | 16.0 GB/s |

## 2. The three access cases (read latency to the first data beat)

| Case | Commands | Formula | DDR4 | LPDDR4 | HBM2 |
|---|---|---|---|---|---|
| Row hit | RD | CL | 16 clk = 13.3 ns | 32 = 20.0 ns | 14 = 14 ns |
| Row miss (bank idle) | ACT, RD | tRCD + CL | 32 = 26.7 ns | 61 = 38.1 ns | 28 = 28 ns |
| Row conflict | PRE, ACT, RD | tRP + tRCD + CL | 48 = 40.0 ns | 88 = 55.0 ns | 42 = 42 ns |

Add one burst (4 / 8 / 2 clocks) for the last beat. A conflict is about 3x a hit, which is the
whole case for FR-FCFS and open-page. A conflict also cannot start before tRAS has elapsed since that
bank's ACT (39 clk on DDR4).

## 3. Why bank groups, and tCCD_L vs tCCD_S

DDR4 doubled the prefetch rate without making the core faster. Banks in one group share I/O gating
that cannot run back-to-back at full speed, so:
- CAS to CAS **in the same bank group** waits tCCD_L (DDR4 6 clk; HBM2 4);
- CAS to CAS **in different bank groups** waits only tCCD_S = the burst length (DDR4 4; HBM2 2).

Full bandwidth therefore needs consecutive bursts to alternate between bank groups. That is why the
XOR mapping interleaves bank-group bits low in the address. LPDDR4 has no bank groups: tCCD = 8 = its
burst, so every column command is back-to-back legal.

## 4. tFAW and why a counter is wrong

ACT draws a current spike. tRRD spaces two ACTs, and **tFAW** limits any window of tFAW cycles to 4 ACTs
(DDR4: tFAW = 26 clk vs 4 x tRRD_S = 16, so it binds). The rule is about **any** window, so the
controller has to remember the times of the last 4 ACTs and check the 5th against the oldest. That is a
sliding window. A counter that resets every tFAW cycles accepts 4 ACTs just before the reset and 4 just
after, which puts 8 in one window. On this project's LPDDR4 and HBM2 profiles tRRD already spaces 5 ACTs
by at least tFAW (64 = 4 x 16; 15 < 16), so tFAW never binds there (`docs/timing_rules.md`, T15).

## 5. Refresh

Every row must be refreshed within the retention time (64 ms at normal temperature). The controller
sends REF on average every **tREFI** (DDR4 7.8 us = 9363 clk). The rank is busy for **tRFC** (8 Gb DDR4:
350 ns = 421 clk). That costs 4.5 % of time on DDR4, 4.6 % on LPDDR4 and 9.0 % on HBM2.
- DDR4 allows **postponing** up to 8 REFs (then 9 back-to-back are owed) and pulling in up to 8 early.
  Postponing keeps REF from landing in the middle of a busy row-hit stream. At debt 8 the controller
  must refresh: precharge all, then REF, so any request that arrives meanwhile waits up to tRP + tRFC.
- **LPDDR4 per-bank refresh (REFpb):** refresh one bank for tRFCpb (90 ns vs 180 ns all-bank) while the
  other 7 keep serving traffic. Needs tREFIpb = tREFI / 8. This exists because of LPDDR4's power and
  latency focus.

## 6. Turnarounds and write batching

The data bus changes direction:
- RD -> WR waits tRTW (DDR4 10 clk). The read data must leave the bus before the write data arrives.
- WR -> RD waits CWL + burst + tWTR (DDR4 19 clk to another BG, 25 to the same BG). The write data
  has to reach the array first.

Alternating reads and writes wastes about 20-30 clocks per switch. So writes wait in a **write buffer**,
and when it passes the high watermark the controller drains writes in a batch down to the low
watermark (one turnaround per batch). The cost: a read that hits a pending write has to be forwarded
from the buffer (this design, plan decision P6), or else wait.

## 7. Scheduling and page policy

- **FCFS** serves the oldest request first. It is simple, and it wastes row hits.
- **FR-FCFS** (first-ready, first-come): ready row hits first, then the oldest. Fewer PRE/ACT, so more
  bandwidth. The risk: a stream of hits to one row starves a miss to another row in the same bank
  forever. The **starvation cap** fixes this: a request older than N cycles goes next regardless.
- **Open page** leaves the row open, which suits locality (sequential, hot rows). **Closed page** sends
  RDA/WRA, which suits random traffic: no conflict penalty, every access pays tRCD + CL, never tRP.
  The adaptive policy closes a row after K idle cycles.
- **Address mapping:** RoBaCo puts the column bits lowest, so a sequential stream stays in one row (good
  locality, one bank busy). XOR mapping hashes low row bits into the bank and bank-group bits. That
  spreads strided patterns, which would otherwise hit the same bank, and alternates bank groups for tCCD_S.

## 8. HBM2

A stack of DRAM dies on a silicon interposer, connected by TSVs: 8 channels of 128 bits each, so 1024
bits per stack. Each channel splits into two 64-bit **pseudo-channels**. They share the command/address
bus but have independent banks and timing, and BL4 gives 32 B per access. The bandwidth comes from width
and channel count, not clock speed (1 GHz here). This project models one pseudo-channel.

## 9. What a real controller adds (spec Q15)

PHY and DFI, training (write leveling, read gate, VREF), ECC, power-down and self-refresh, multiple
ranks with rank-to-rank timing, QoS and arbitration across many ports, refresh pull-in, and
temperature-dependent refresh rates. This project has none of these (README "Scope").
