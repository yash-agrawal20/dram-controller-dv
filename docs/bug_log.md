# Bug log

RTL bugs found during verification, in the order they were found. Bench bugs are not listed here; they
are mentioned in the stage notes of `docs/rtl_design.md`. Each entry says how the bug was found, so the
log also shows which part of the verification found what.

| ID | Found | Block | Found by |
|---|---|---|---|
| BUG-001 | Stage 4, 2026-12-23 | arrival order (D4) | starvation test, HBM2, traced because its latency looked high |
| BUG-002 | Stage 6, 2026-12-24 | refresh (D12) | UVM row-conflict (ping-pong) test, LPDDR4; DRAM-bus PREA/REF count |

## BUG-001: arrival order wraps when a request waits long

**Symptom.** In the starvation test on HBM2 (a read to row 1 behind a stream of row hits to row 0 of the
same bank), the starved read was served 602 cycles after it arrived, with a 256-cycle cap. DDR4 and
LPDDR4 gave 335 and 370 cycles. HBM2 has the fastest timings, so it should have been the quickest, and the
bench's limit (cap + 400) had let it pass.

**Cause.** Arrival order came from a 7-bit sequence number per request, compared modulo 128. The design
note argued that at most 32 requests are queued, so two queued requests are always less than 64 numbers
apart. That bounds the wrong thing: the distance between two queued requests is the number of requests
that *arrived* between them. While the victim waited, the hit stream kept arriving. On HBM2 a read needs
only 4 R beats, so about 64 arrived in under 256 cycles. The modular compare then saw the victim as
younger than the newest requests. The trace showed the scheduler's "oldest" entry jumping from the victim
(219 cycles waited) to an entry that had waited 53. The cap fired only after the victim happened to look
oldest again.

The same compare also decides the hazard order (RAW, WAR, WAW) and same-ID read order. A long wait could
therefore also have reordered two reads of one ID, or a read and a write to one address. DDR4 and LPDDR4
did not show it in this test only because their 8-beat R bursts slowed the arrivals.

**Fix.** An age matrix (`rtl/age_matrix.sv`, D4 revised): one bit per pair of the 32 queue slots, set at
arrival. It is exact for any waiting time. After the fix HBM2 gives 310 cycles. The starvation test's limit
is now cap + 200, which would have failed the bug.

**Lesson.** The bound "fewer than 2^(n-1) apart" holds only if it is stated over arrivals, not occupancy.
Mutant idea for Stage 7: an age matrix that skips the same-cycle read-before-write bit.

## BUG-002: an opportunistic refresh closes every bank and is then dropped

**Symptom.** The UVM ping-pong test (`mc_row_conflict_test`: reads alternating between two rows of one
bank, one at a time) expects every request after the first to be a row conflict. On LPDDR4 seed 1 only 59 of
64 were; the others were row misses. The DRAM bus showed 5 PREA but only 1 REF.

**Cause.** Refresh may run early, when it is due and no request is queued (D12). The scheduler re-decided
this every cycle: `ref_go` needed `!have_req` again on the cycle after the PREA. In this test the next read
arrived while the PREA's tRP was still running, so `ref_go` dropped, the REF never issued, and the read
found its bank closed (a miss instead of a conflict). The work of the PREA was wasted and the refresh was
still owed. Four of the five early refreshes in that run were abandoned this way. The Stage 5 cover T23
(PREA then ACT at exactly tRPab) was hit by the same sequence, which was misread then as normal traffic.

Nothing illegal happened, so no assertion could fire: the timing was legal and the debt never passed 8.
Only a check on how the controller used the bus (the test's conflict count) showed it.

**Fix.** A `ref_commit` flop in the scheduler (D12 revised). It is set when refresh issues its PREA (or
per-bank PRE) and cleared when the REF/REFpb issues. While it is set, refresh keeps going and holds the
requests that would reopen the closed banks, the same way urgent refresh does. `idle` also waits for it, so
CTRL cannot switch refresh mode in the middle of one.

**Lesson.** A choice that has already spent a bus command should not be undone by a later cycle's
condition. Performance checks in tests catch bugs that legal-only assertions cannot. Mutant idea for
Stage 7: drop `ref_commit` from `ref_go`.
