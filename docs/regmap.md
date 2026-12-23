# APB register map (draft, finalized in Stage 4)

APB3 slave, 32-bit registers, byte addresses, word-aligned. PSLVERR is raised, and the write is
dropped, for:
- an unmapped or unaligned address;
- a write to a read-only register;
- a write to a timing register or to `CTRL` while the controller is not idle. Plan decision P7: idle =
  init done, both queues empty, no CAS data in flight, no refresh in progress.

Reset values of the timing registers are the selected profile's `*_DEF` values (`rtl/mc_cfg_pkg.sv`).

## Control and status

| Offset | Name | Access | Fields |
|---|---|---|---|
| 0x000 | ID | RO | [7:0] PROFILE_ID (0 DDR4, 1 LPDDR4, 2 HBM2), [15:8] N_BANKS, [23:16] BL, [31:24] version |
| 0x004 | STATUS | RO | [0] init_done, [1] idle, [2] drain_mode, [6:3] ref_debt, [11:7] rd_queue_count, [16:12] wbuf_count |
| 0x008 | CTRL | RW, idle only | [0] sched_mode (0 FCFS, 1 FR-FCFS), [2:1] page_policy (0 open, 1 closed, 2 adaptive), [3] addr_map (0 RoBaCo, 1 BG-XOR), [4] starve_en, [5] ref_postpone_en, [6] refpb_en (ignored unless REFPB_EN) |
| 0x00C | STARVE_CAP | RW | [15:0] starvation cap N in cycles |
| 0x010 | ADAPT_IDLE | RW | [15:0] adaptive page policy: close after K idle cycles |
| 0x014 | WBUF_WM | RW | [4:0] low watermark, [12:8] high watermark |
| 0x018 | CNT_CTRL | WO | [0] clear all performance counters (self-clearing) |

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

Stage 4 generates this table and the RAL model from the same `TIMING` list, so they cannot drift.

## Performance counters (RO, 32-bit, saturating)

| Offset | Name |
|---|---|
| 0x100 | RD_COUNT |
| 0x104 | WR_COUNT |
| 0x108 | ROW_HIT |
| 0x10C | ROW_MISS (bank was idle) |
| 0x110 | ROW_CONFLICT (another row was open) |
| 0x114 | REF_COUNT |
| 0x118 | REF_POSTPONED |
| 0x11C | RD_LAT_SUM_LO (sum of read latencies, AR handshake to last R beat) |
| 0x120 | RD_LAT_SUM_HI |
| 0x124 | STARVE_EVENTS (starvation cap fired) |
| 0x128 | RAW_FORWARDS (reads served from the write buffer) |
