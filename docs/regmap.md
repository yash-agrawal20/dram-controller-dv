# APB register map

APB3 slave (`rtl/apb_regs.sv`), 32-bit registers, 12-bit byte addresses, word-aligned, no wait states
(PREADY = 1). PSLVERR is raised, and a write is dropped, for (D22):
- an unmapped or unaligned address (a read then returns 0);
- a write to a read-only register;
- a write to a timing register or to `CTRL` while the controller is not idle. Plan decision P7 and D23:
  idle = init done, no AXI transaction between its address handshake and its response, both queues
  empty, no CAS data in flight, no refresh in progress;
- a value the controller cannot use: `CTRL.page_policy` = 3, or `WBUF_WM` with hi = 0, hi > 16 or lo >= hi.

Reset values of the timing registers are the selected profile's `*_DEF` values (`rtl/mc_cfg_pkg.sv`).

## Control and status

| Offset | Name | Access | Reset | Fields |
|---|---|---|---|---|
| 0x000 | ID | RO | | [7:0] PROFILE_ID (0 DDR4, 1 LPDDR4, 2 HBM2), [15:8] N_BANKS, [23:16] BL, [31:24] version (1) |
| 0x004 | STATUS | RO | | [0] init_done, [1] idle, [2] drain_mode, [6:3] ref_debt, [11:7] rd_queue_count, [16:12] wbuf_count, [17] err_ref_overflow, [18] err_wr_late, [19] err_rd_orphan (the three error bits are sticky and never set in a correct design) |
| 0x008 | CTRL | RW, idle only | 0x31 | [0] sched_mode (0 FCFS, 1 FR-FCFS), [2:1] page_policy (0 open, 1 closed, 2 adaptive, 3 reserved: PSLVERR), [3] addr_map (0 RoBaCo, 1 BG-XOR), [4] starve_en, [5] ref_postpone_en, [6] refpb_en (reads 0 unless the profile has per-bank refresh) |
| 0x00C | STARVE_CAP | RW | 256 | [15:0] starvation cap in cycles (D14) |
| 0x010 | ADAPT_IDLE | RW | 32 | [15:0] adaptive page policy: close a bank after this many idle cycles (D17) |
| 0x014 | WBUF_WM | RW | 0x0C04 | [4:0] low watermark, [12:8] high watermark (D13) |
| 0x018 | CNT_CTRL | WO | | [0] write 1: clear all performance counters. Reads 0. |

## Timing registers (RW, idle only)

One register per parameter, at `0x040 + 4 x index`, in the order of `TIMING` in `scripts/gen_cfg.py`.
The fields are 8 bits wide, except tRFC, tREFI, tRFCpb and tREFIpb, which are 16 bits.

| Offset | Name | Offset | Name |
|---|---|---|---|
| 0x040 | T_CL | 0x06C | T_TCCD_S |
| 0x044 | T_CWL | 0x070 | T_TCCD_L |
| 0x048 | T_TRCD_RD | 0x074 | T_TWTR_S |
| 0x04C | T_TRCD_WR | 0x078 | T_TWTR_L |
| 0x050 | T_TRP | 0x07C | T_TRTW |
| 0x054 | T_TRPAB | 0x080 | T_TRTP |
| 0x058 | T_TRAS | 0x084 | T_TWR |
| 0x05C | T_TRC | 0x088 | T_TRFC (16-bit) |
| 0x060 | T_TRRD_S | 0x08C | T_TREFI (16-bit) |
| 0x064 | T_TRRD_L | 0x090 | T_TRFCPB (16-bit) |
| 0x068 | T_TFAW | 0x094 | T_TREFIPB (16-bit) |

`scripts/gen_cfg.py` generates `timing_get` / `timing_set` in `rtl/mc_cfg_pkg.sv` from the same `TIMING`
list as the `timing_t` bundle, and `apb_regs.sv` decodes the timing registers through them, so the RTL map
cannot drift from the bundle. The Stage 6 RAL model is generated from the same list.

## Performance counters (RO, 32-bit, saturating)

| Offset | Name |
|---|---|
| 0x100 | RD_COUNT (supported reads accepted) |
| 0x104 | WR_COUNT (supported writes accepted into the write buffer) |
| 0x108 | ROW_HIT |
| 0x10C | ROW_MISS (the request needed an ACT: bank closed) |
| 0x110 | ROW_CONFLICT (the request needed a PRE: another row open) |
| 0x114 | REF_COUNT (REF and REFpb) |
| 0x118 | REF_POSTPONED (a refresh interval elapsed while a refresh was still owed) |
| 0x11C | RD_LAT_SUM_LO (sum of read latencies in cycles, AR handshake to last R beat, all reads; D21) |
| 0x120 | RD_LAT_SUM_HI |
| 0x124 | STARVE_EVENTS (requests served by the starvation cap) |
| 0x128 | RAW_FORWARDS (reads served from the write buffer) |

Classification (D20): a request is a conflict if its next command was ever a PRE, a miss if it was ever an
ACT, else a hit; counted when its CAS issues. So ROW_HIT + ROW_MISS + ROW_CONFLICT = RD_COUNT - RAW_FORWARDS
+ WR_COUNT once all traffic has finished.
