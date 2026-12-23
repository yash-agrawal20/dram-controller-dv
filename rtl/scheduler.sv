// scheduler: picks the one command issued this cycle (spec 3.2 items 4-6; P9).
//
// Structure (kept for FR-FCFS in Stage 4): for every queued entry (reads 0..QDEPTH-1, writes
// QDEPTH..2*QDEPTH-1) compute the next command it needs and whether that command is legal now:
//   bank closed           -> ACT                    (timing: ok_act)
//   bank open, same row   -> RD/WR, or RDA/WRA when the page policy is closed
//                                                   (timing: ok_rd/ok_wr; data-path credits [D9])
//   bank open, other row  -> PRE                    (timing: ok_pre)
// Selection, Stage 2: FCFS = the oldest entry (by sequence number) is served, and only it; if its
// command is not legal this cycle, nothing is issued for requests (strict head-of-line) [D11].
//
// Refresh has priority over requests [D12]:
//   all-bank: refresh runs when `urgent`, or when `due` and no request is queued. It closes every
//             open bank with one PREA, then issues REF. While urgent, no request command issues.
//   per-bank: the same, for the one target bank: PRE it if open, then REFpb. Requests to other banks
//             keep going; while urgent, a request to the target bank waits.
// PRE is issued only to an open bank and PREA only when some bank is open (rule C03).
module scheduler
  import mc_cfg_pkg::*;
  import mc_pkg::*;
(
/* verilator lint_off UNUSEDSIGNAL */  // Stage 2 uses page_policy only
  input  ctrl_t                   ctrl,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic                    init_done,
  input  cmd_e                    init_cmd,
  input  logic [ROW_BITS-1:0]     init_mr,
  // queues
  input  logic [QDEPTH-1:0]       rq_valid,
  input  req_t                    rq_entry [QDEPTH],
  input  logic [QDEPTH-1:0]       wq_valid,
  input  req_t                    wq_entry [QDEPTH],
  // bank state
  input  logic [N_BANKS-1:0]      bank_open,
  input  logic [ROW_BITS-1:0]     bank_row [N_BANKS],
  // timing
  input  logic [N_BANKS-1:0]      ok_act,
  input  logic [N_BANKS-1:0]      ok_rd,
  input  logic [N_BANKS-1:0]      ok_wr,
  input  logic [N_BANKS-1:0]      ok_pre,
  input  logic [N_BANKS-1:0]      ok_refpb,
  input  logic                    ok_prea,
  input  logic                    ok_ref,
  // refresh
  input  logic                    ref_due,
  input  logic                    ref_urgent,
  input  logic                    pb_mode,
  input  logic [RIDX_W-1:0]       pb_bank,
  // data-path credits
  input  logic                    rd_credit,
  input  logic                    wr_credit,
  // command out
  output cmd_e                    cmd,
  output logic [RIDX_W-1:0]       cmd_bidx,
  output logic [ROW_BITS-1:0]     cmd_row,
  output logic [COL_BITS-1:0]     cmd_col,
  output logic [ID_W-1:0]         cmd_id,
  // dequeue on CAS
  output logic                    rq_deq,
  output logic                    wq_deq,
  output logic [QIDX_W-1:0]       deq_idx,
  // status
  output logic                    ref_active      // refresh owns the bus this cycle (coverage)
);
  localparam integer NE = 2 * QDEPTH;

  // ---- unified view of both queues ----
  logic [NE-1:0] e_valid;
  req_t          e      [NE];
  always_comb
    for (int i = 0; i < QDEPTH; i++) begin
      e_valid[i]          = rq_valid[i];
      e[i]                = rq_entry[i];
      e_valid[QDEPTH + i] = wq_valid[i];
      e[QDEPTH + i]       = wq_entry[i];
    end

  // ---- per-entry next command and readiness ----
  cmd_e          e_cmd   [NE];
  logic [NE-1:0] e_ready;
  logic [NE-1:0] e_hit;
  always_comb
    for (int i = 0; i < NE; i++) begin
      logic [RIDX_W-1:0] b;
      logic              closed_pg;
      b         = e[i].bidx;
      closed_pg = (ctrl.page_policy == 2'd1);
      e_hit[i]  = bank_open[b] && (bank_row[b] == e[i].row);
      if (!bank_open[b]) begin
        e_cmd[i]   = CMD_ACT;
        e_ready[i] = ok_act[b];
      end else if (e_hit[i]) begin
        if (e[i].is_write) begin
          e_cmd[i]   = closed_pg ? CMD_WRA : CMD_WR;
          e_ready[i] = ok_wr[b] && wr_credit;
        end else begin
          e_cmd[i]   = closed_pg ? CMD_RDA : CMD_RD;
          e_ready[i] = ok_rd[b] && rd_credit;
        end
      end else begin
        e_cmd[i]   = CMD_PRE;
        e_ready[i] = ok_pre[b];
      end
      e_ready[i] = e_ready[i] && e_valid[i];
    end

  // ---- FCFS: the oldest valid entry [D11] ----
  logic                  have_req;
  logic [$clog2(NE)-1:0] oldest;
  always_comb begin
    have_req = 1'b0;
    oldest   = '0;
    for (int i = 0; i < NE; i++)
      if (e_valid[i] && (!have_req || seq_older(e[i].seq, e[oldest].seq))) begin
        have_req = 1'b1;
        oldest   = ($clog2(NE))'(i);
      end
  end

  // ---- refresh [D12] ----
  logic any_open, ref_go, ref_ok, block_req;
  cmd_e ref_cmd;
  logic [RIDX_W-1:0] ref_bidx;
  always_comb begin
    any_open = |bank_open;
    ref_go   = init_done && (ref_urgent || (ref_due && !have_req));
    ref_cmd  = CMD_NOP;
    ref_bidx = '0;
    ref_ok   = 1'b0;
    if (ref_go) begin
      if (!pb_mode) begin
        if (any_open) begin ref_cmd = CMD_PREA; ref_ok = ok_prea; end
        else          begin ref_cmd = CMD_REF;  ref_ok = ok_ref;  end
      end else begin
        ref_bidx = pb_bank;
        if (bank_open[pb_bank]) begin ref_cmd = CMD_PRE;   ref_ok = ok_pre[pb_bank];   end
        else                    begin ref_cmd = CMD_REFPB; ref_ok = ok_refpb[pb_bank]; end
      end
    end
    // which requests refresh holds back
    if (!ref_go || !ref_urgent) block_req = 1'b0;
    else if (!pb_mode)          block_req = 1'b1;
    else                        block_req = (e[oldest].bidx == pb_bank);
  end

  // ---- final choice ----
  always_comb begin
    cmd      = CMD_NOP;
    cmd_bidx = '0;
    cmd_row  = '0;
    cmd_col  = '0;
    cmd_id   = '0;
    rq_deq   = 1'b0;
    wq_deq   = 1'b0;
    deq_idx  = '0;
    ref_active = 1'b0;
    if (!init_done) begin
      cmd     = init_cmd;
      cmd_row = init_mr;
    end else if (ref_go && ref_ok) begin
      cmd        = ref_cmd;
      cmd_bidx   = ref_bidx;
      ref_active = 1'b1;
    end else if (have_req && e_ready[oldest] && !block_req) begin
      cmd      = e_cmd[oldest];
      cmd_bidx = e[oldest].bidx;
      cmd_row  = e[oldest].row;
      cmd_col  = e[oldest].col;
      cmd_id   = e[oldest].id;
      if (is_cas(e_cmd[oldest])) begin
        rq_deq  = !e[oldest].is_write;
        wq_deq  =  e[oldest].is_write;
        deq_idx = QIDX_W'(oldest);
      end
    end
  end
endmodule
