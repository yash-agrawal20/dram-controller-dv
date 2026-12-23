# Bug log

RTL bugs found during verification, in the order they were found. Bench bugs are not listed here; they
are mentioned in the stage notes of `docs/rtl_design.md`. Each entry says how the bug was found, so the
log also shows which part of the verification found what.

| ID | Found | Block | Found by |
|---|---|---|---|
| BUG-001 | Stage 4, 2026-12-23 | arrival order (D4) | starvation test, HBM2, traced because its latency looked high |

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
