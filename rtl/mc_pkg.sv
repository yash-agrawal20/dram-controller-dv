// mc_pkg: types shared by every mc_lite block and the testbench.
// Profile-dependent sizes come from mc_cfg_pkg (generated, plan decision P1).
/* verilator lint_off UNUSEDPARAM */  // each module uses only some of these
package mc_pkg;
  import mc_cfg_pkg::*;

  // DRAM command bus encoding (spec 3.1). One command per cycle (P9).
  typedef enum logic [3:0] {
    CMD_NOP   = 4'd0,
    CMD_ACT   = 4'd1,
    CMD_RD    = 4'd2,
    CMD_WR    = 4'd3,
    CMD_RDA   = 4'd4,
    CMD_WRA   = 4'd5,
    CMD_PRE   = 4'd6,
    CMD_PREA  = 4'd7,
    CMD_REF   = 4'd8,
    CMD_REFPB = 4'd9,
    CMD_MRS   = 4'd10   // init only; the mode-register payload travels on the row field
  } cmd_e;

  // Bank states (spec 3.2 item 3), as seen by coverage and the scheduler.
  typedef enum logic [2:0] {
    BS_IDLE        = 3'd0,   // closed, ACT legal as far as this bank is concerned
    BS_ACTIVATING  = 3'd1,   // open, tRCD not yet elapsed
    BS_ACTIVE      = 3'd2,   // open row, CAS legal as far as this bank is concerned
    BS_PRECHARGING = 3'd3,   // closed, tRP / auto-precharge recovery running
    BS_REFRESHING  = 3'd4    // closed, inside tRFC (all-bank) or tRFCpb (this bank)
  } bank_state_e;

  localparam integer QDEPTH   = 16;             // entries per request queue (spec 3.2 item 2)
  localparam integer QIDX_W   = $clog2(QDEPTH);
  localparam integer ID_W     = 4;               // AXI ID width (spec 3.1)
  localparam integer SEQ_W    = 7;               // arrival sequence number, see req_queue [D4]
  localparam integer BURST_W  = BURST_BYTES * 8; // one DRAM burst of data
  localparam integer CNT_W    = 10;              // narrow timing counters: sums of up to four 8-bit fields
  localparam integer DEBT_W   = 4;               // refresh debt 0..REF_POSTPONE_MAX
  localparam integer RIDX_W   = (BANK_IDX_BITS > 0) ? BANK_IDX_BITS : 1;

  // Controller mode bits (CTRL register, docs/regmap.md). Stage 2 uses only some of them.
  typedef struct packed {
    logic       refpb_en;         // per-bank refresh (only if REFPB_EN)
    logic       ref_postpone_en;  // allow postponing refresh while busy
    logic       starve_en;        // FR-FCFS starvation cap
    logic       addr_map;         // 0 RoBaCo, 1 BG-XOR
    logic [1:0] page_policy;      // 0 open, 1 closed, 2 adaptive
    logic       sched_mode;       // 0 FCFS, 1 FR-FCFS
  } ctrl_t;

  localparam ctrl_t CTRL_DEF = '{refpb_en: 1'b0, ref_postpone_en: 1'b1, starve_en: 1'b1,
                                 addr_map: 1'b0, page_policy: 2'd0, sched_mode: 1'b0};

  // A decoded request as stored in a queue.
  typedef struct packed {
    logic                 is_write;
    logic [ID_W-1:0]      id;
    logic [SEQ_W-1:0]     seq;      // arrival order across both queues
    logic [ROW_BITS-1:0]  row;
    logic [BG_W-1:0]      bg;
    logic [RIDX_W-1:0]    bidx;     // flat bank index {bg, bank}
    logic [COL_BITS-1:0]  col;      // burst-column address
  } req_t;

  // Flat bank index -> bank group (0 when there are no bank groups).
  function automatic logic [BG_W-1:0] bg_of(input logic [RIDX_W-1:0] b);
    if (HAS_BG != 0) return BG_W'(b >> BANK_BITS);
    else             return '0;
  endfunction

  // Bank within its group.
  function automatic logic [RIDX_W-1:0] bank_in_bg(input logic [RIDX_W-1:0] b);
    return b & RIDX_W'(N_BANK_PER_BG - 1);
  endfunction

  // a is older than b, for sequence numbers that are less than half the range apart [D4].
  function automatic logic seq_older(input logic [SEQ_W-1:0] a, input logic [SEQ_W-1:0] b);
    logic [SEQ_W-1:0] d;
    d = b - a;
    return (d != 0) && !d[SEQ_W-1];
  endfunction

  function automatic logic is_cas(input cmd_e c);
    return c inside {CMD_RD, CMD_WR, CMD_RDA, CMD_WRA};
  endfunction
  function automatic logic is_rd(input cmd_e c);
    return c inside {CMD_RD, CMD_RDA};
  endfunction
  function automatic logic is_wr(input cmd_e c);
    return c inside {CMD_WR, CMD_WRA};
  endfunction
endpackage
/* verilator lint_on UNUSEDPARAM */
