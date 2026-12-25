// mc_core: the controller without its bus interfaces. Stage 2 drives it directly through simple
// valid/ready request ports; Stage 4 puts the AXI4 front end and APB registers around it (mc_lite).
//
// Two enqueue ports (reads, writes) so the AXI front end can present both in one cycle. Arrival order
// across both queues is kept by an age matrix [D4]; when both enqueue in the same cycle the read is
// treated as older. An unsupported read (rd_req_err) is queued like any read and
// answered with SLVERR in its turn, so it keeps its place among the reads of its ID [D19].
// Write drain mode [D13]: on when the write buffer holds WBUF_WM.hi writes, off again at WBUF_WM.lo.
// [D10] Every DRAM-side output is registered: the bus shows a command one cycle after the scheduler
// picks it, and the write data path is delayed by the same register, so CWL holds on the bus.
module mc_core
  import mc_cfg_pkg::*;
  import mc_pkg::*;
(
  input  logic                    clk,
  input  logic                    rst_n,
  input  timing_t                 tim,
  input  ctrl_t                   ctrl,
  input  pol_t                    pol,
  // read requests
  input  logic                    rd_req_valid,
  output logic                    rd_req_ready,
  input  logic [ID_W-1:0]         rd_req_id,
  input  logic [ADDR_BITS-1:0]    rd_req_addr,
  input  logic                    rd_req_err,
  input  logic [7:0]              rd_req_len,
  // write requests (posted)
  input  logic                    wr_req_valid,
  output logic                    wr_req_ready,
  input  logic [ID_W-1:0]         wr_req_id,
  input  logic [ADDR_BITS-1:0]    wr_req_addr,
  input  logic [BURST_W-1:0]      wr_req_data,
  input  logic [BURST_BYTES-1:0]  wr_req_mask,
  // read responses
  output logic                    rsp_valid,
  input  logic                    rsp_ready,
  output logic [ID_W-1:0]         rsp_id,
  output logic                    rsp_err,
  output logic [7:0]              rsp_len,
  output logic [BURST_W-1:0]      rsp_data,
  // DRAM command / data bus ("DFI-style", not DFI-compliant)
  output cmd_e                    dram_cmd,
  output logic [BG_W-1:0]         dram_bg,
  output logic [BANK_BITS-1:0]    dram_bank,
  output logic [ROW_BITS-1:0]     dram_row,
  output logic [COL_BITS-1:0]     dram_col,
  output logic                    dram_wvalid,
  output logic [DATA_W-1:0]       dram_wdata,
  output logic [DATA_W/8-1:0]     dram_wmask,
  input  logic                    dram_rvalid,
  input  logic [DATA_W-1:0]       dram_rdata,
  // status
  output logic                    init_done,
  output logic                    idle,
  output logic                    drain_mode,
  output logic [QIDX_W:0]         rq_count,
  output logic [QIDX_W:0]         wq_count,
  output ev_t                     ev,
  output logic [DEBT_W-1:0]       ref_debt,
  output logic                    err_ref_overflow,
  output logic                    err_wr_late,
  output logic                    err_rd_orphan,
  output bank_state_e             bank_state [N_BANKS]
);
  // ---------------- front end: address map ----------------
  logic                rd_acc, wr_acc;
  logic                rq_rdy, wq_rdy;
  req_t                rd_new, wr_new;
  logic [ROW_BITS-1:0] rd_row, wr_row;
  logic [RIDX_W-1:0]   rd_b, wr_b;
  logic [COL_BITS-1:0] rd_col, wr_col;

  addr_map u_map_rd (.mode(ctrl.addr_map), .addr(rd_req_addr), .row(rd_row), .bidx(rd_b), .col(rd_col));
  addr_map u_map_wr (.mode(ctrl.addr_map), .addr(wr_req_addr), .row(wr_row), .bidx(wr_b), .col(wr_col));

  assign rd_req_ready = rq_rdy && init_done;
  assign wr_req_ready = wq_rdy && init_done;
  assign rd_acc = rd_req_valid && rd_req_ready;
  assign wr_acc = wr_req_valid && wr_req_ready;

  always_comb begin
    rd_new = '{is_write: 1'b0, err: rd_req_err, len: rd_req_len, id: rd_req_id,
               row: rd_row, bg: bg_of(rd_b), bidx: rd_b, col: rd_col};
    wr_new = '{is_write: 1'b1, err: 1'b0, len: 8'(RD_LEN), id: wr_req_id,
               row: wr_row, bg: bg_of(wr_b), bidx: wr_b, col: wr_col};
  end


  // ---------------- queues ----------------
  logic [QDEPTH-1:0]      rq_valid, wq_valid, rq_full_unused, wq_full;
  logic [QDEPTH-1:0]      rq_miss, rq_conf, wq_miss, wq_conf;
  logic [QDEPTH-1:0]      rq_mark_miss, rq_mark_conf, wq_mark_miss, wq_mark_conf;
  req_t                   rq_entry [QDEPTH], wq_entry [QDEPTH];
  logic [15:0]            rq_wait  [QDEPTH], wq_wait  [QDEPTH];
  logic                   rq_deq, wq_deq, virt, virt_err;
  logic [7:0]             virt_len;
  logic [QIDX_W-1:0]      deq_idx, fwd_src, rq_enq_idx, wq_enq_idx;
  logic [2*QDEPTH-1:0]    older [2*QDEPTH];
  logic [BURST_W-1:0]     wq_data, fwd_data, rq_data_unused, rq_data2_unused;
  logic [BURST_BYTES-1:0] wq_mask, rq_mask_unused;

  req_queue #(.WITH_DATA(1'b0)) u_rq (
    .clk, .rst_n,
    .enq_valid(rd_acc), .enq_ready(rq_rdy), .enq_req(rd_new), .enq_idx(rq_enq_idx), .enq_data('0), .enq_mask('0),
    .deq_valid(rq_deq), .deq_idx(deq_idx), .mark_miss(rq_mark_miss), .mark_conflict(rq_mark_conf),
    .valid(rq_valid), .entry(rq_entry), .wait_cnt(rq_wait), .full(rq_full_unused),
    .miss(rq_miss), .conflict(rq_conf), .count(rq_count),
    .rd_idx('0), .rd_data(rq_data_unused), .rd_mask(rq_mask_unused), .rd2_idx('0), .rd2_data(rq_data2_unused));

  req_queue #(.WITH_DATA(1'b1)) u_wq (
    .clk, .rst_n,
    .enq_valid(wr_acc), .enq_ready(wq_rdy), .enq_req(wr_new), .enq_idx(wq_enq_idx), .enq_data(wr_req_data),
    .enq_mask(wr_req_mask),
    .deq_valid(wq_deq), .deq_idx(deq_idx), .mark_miss(wq_mark_miss), .mark_conflict(wq_mark_conf),
    .valid(wq_valid), .entry(wq_entry), .wait_cnt(wq_wait), .full(wq_full),
    .miss(wq_miss), .conflict(wq_conf), .count(wq_count),
    .rd_idx(deq_idx), .rd_data(wq_data), .rd_mask(wq_mask), .rd2_idx(fwd_src), .rd2_data(fwd_data));

  // arrival order [D4]: reads in slots 0..QDEPTH-1, writes in QDEPTH..2*QDEPTH-1
  age_matrix u_age (
    .clk, .rst_n, .valid({wq_valid, rq_valid}),
    .enq_a(rd_acc), .idx_a({1'b0, rq_enq_idx}), .enq_b(wr_acc), .idx_b({1'b1, wq_enq_idx}), .older);

  // write drain mode [D13]: hysteresis between the two watermarks
  always_ff @(posedge clk or negedge rst_n)
    if (!rst_n)                    drain_mode <= 1'b0;
    else if (wq_count >= pol.wm_hi) drain_mode <= 1'b1;
    else if (wq_count <= pol.wm_lo) drain_mode <= 1'b0;

  // ---------------- init, tracker, banks, refresh ----------------
  cmd_e                init_cmd, s_cmd;
  logic [ROW_BITS-1:0] init_mr, s_row;
  logic [RIDX_W-1:0]   s_bidx;
  logic [COL_BITS-1:0] s_col;
  logic [ID_W-1:0]     s_id;

  init_seq u_init (.clk, .rst_n, .cmd(init_cmd), .mr_index(init_mr), .done(init_done));

  logic [N_BANKS-1:0] ok_act, ok_rd, ok_wr, ok_pre, ok_refpb, act_wait, cas_wait;
  logic               ok_prea, ok_ref, rank_busy;

  timing_tracker u_tt (
    .clk, .rst_n, .tim, .cmd(s_cmd), .cmd_bidx(s_bidx),
    .ok_act, .ok_rd, .ok_wr, .ok_pre, .ok_refpb, .ok_prea, .ok_ref,
    .act_wait, .cas_wait, .rank_busy);

  logic [N_BANKS-1:0]  bank_open;
  logic [ROW_BITS-1:0] bank_row  [N_BANKS];
  logic [15:0]         bank_idle [N_BANKS];
  for (genvar b = 0; b < N_BANKS; b++) begin : g_bank
    bank_fsm #(.BANK(b)) u_bank (
      .clk, .rst_n, .cmd(s_cmd), .cmd_bidx(s_bidx), .cmd_row(s_row),
      .act_wait(act_wait[b]), .cas_wait(cas_wait[b]), .rank_busy,
      .is_open(bank_open[b]), .open_row(bank_row[b]), .idle_cnt(bank_idle[b]), .state(bank_state[b]));
  end

  logic              ref_due, ref_urgent, pb_mode, ref_postponed, ref_active, ref_commit;
  logic [RIDX_W-1:0] pb_bank;
  refresh u_ref (
    .clk, .rst_n, .en(init_done), .tim, .ctrl, .cmd(s_cmd), .cmd_bidx(s_bidx),
    .pb_mode, .pb_bank, .debt(ref_debt), .due(ref_due), .urgent(ref_urgent),
    .postponed(ref_postponed), .overflow(err_ref_overflow));

  // ---------------- data path ----------------
  logic rd_credit, wr_credit;
  logic wd_valid, wd_empty;
  logic [DATA_W-1:0]   wd_data;
  logic [DATA_W/8-1:0] wd_mask;

  wr_data u_wd (
    .clk, .rst_n, .tim, .push(is_wr(s_cmd)), .push_data(wq_data), .push_mask(wq_mask),
    .can_accept(wr_credit), .dram_wvalid(wd_valid), .dram_wdata(wd_data), .dram_wmask(wd_mask),
    .empty(wd_empty), .late(err_wr_late));

  rd_return u_rr (
    .clk, .rst_n, .push(is_rd(s_cmd)), .push_virt(virt), .push_err(virt_err), .push_len(virt_len),
    .push_data(fwd_data), .push_id(s_id), .can_issue(rd_credit),
    .dram_rvalid, .dram_rdata, .rsp_valid, .rsp_ready, .rsp_id, .rsp_err, .rsp_len, .rsp_data,
    .orphan(err_rd_orphan));

  // ---------------- scheduler ----------------
  logic starve_served, hol_mode;
  scheduler u_sched (
    .clk, .rst_n, .ctrl, .pol, .drain(drain_mode), .init_done, .init_cmd, .init_mr,
    .rq_valid, .rq_entry, .rq_wait, .wq_valid, .wq_entry, .wq_wait, .wq_full, .older,
    .bank_open, .bank_row, .bank_idle,
    .ok_act, .ok_rd, .ok_wr, .ok_pre, .ok_refpb, .ok_prea, .ok_ref,
    .ref_due, .ref_urgent, .pb_mode, .pb_bank,
    .rd_credit, .wr_credit,
    .cmd(s_cmd), .cmd_bidx(s_bidx), .cmd_row(s_row), .cmd_col(s_col), .cmd_id(s_id),
    .rq_deq, .wq_deq, .deq_idx, .virt, .virt_err, .virt_len, .fwd_src,
    .rq_mark_miss, .rq_mark_conflict(rq_mark_conf), .wq_mark_miss, .wq_mark_conflict(wq_mark_conf),
    .starve_served, .hol_mode, .ref_active, .ref_commit);

  // ---------------- performance events [D20] ----------------
  logic cas_v, cas_miss, cas_conf;
  always_comb begin
    cas_v    = is_cas(s_cmd);
    cas_miss = rq_deq ? rq_miss[deq_idx] : wq_miss[deq_idx];
    cas_conf = rq_deq ? rq_conf[deq_idx] : wq_conf[deq_idx];
    ev.hit       = cas_v && !cas_miss && !cas_conf;
    ev.miss      = cas_v && cas_miss && !cas_conf;
    ev.conflict  = cas_v && cas_conf;
    ev.refresh   = (s_cmd == CMD_REF) || (s_cmd == CMD_REFPB);
    ev.postponed = ref_postponed;
    ev.starve    = starve_served;
    ev.fwd       = virt && !virt_err;
  end

  // ---------------- registered DRAM outputs [D10] ----------------
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      dram_cmd <= CMD_NOP; dram_bg <= '0; dram_bank <= '0; dram_row <= '0; dram_col <= '0;
      dram_wvalid <= 1'b0; dram_wdata <= '0; dram_wmask <= '0;
    end else begin
      dram_cmd    <= s_cmd;
      dram_bg     <= bg_of(s_bidx);
      dram_bank   <= BANK_BITS'(bank_in_bg(s_bidx));
      dram_row    <= s_row;
      dram_col    <= s_col;
      dram_wvalid <= wd_valid;
      dram_wdata  <= wd_data;
      dram_wmask  <= wd_mask;
    end
  end

  // Reads issued but not yet handed to the response port (at most rd_return's RFD credits).
  logic [4:0] rd_outstanding;
  always_ff @(posedge clk or negedge rst_n)
    if (!rst_n) rd_outstanding <= '0;
    else        rd_outstanding <= rd_outstanding + 5'(is_rd(s_cmd) || virt) - 5'(rsp_valid && rsp_ready);

  // Idle (P7: timing registers writable): nothing queued, in flight or refreshing.
  assign idle = init_done && (rq_count == 0) && (wq_count == 0) && (rd_outstanding == 0)
             && wd_empty && !dram_wvalid && !rank_busy && !ref_active && !ref_commit;

  /* verilator lint_off UNUSEDSIGNAL */
  logic unused;
  assign unused = ^{rq_data_unused, rq_mask_unused, rq_data2_unused, rq_full_unused, hol_mode};
  /* verilator lint_on UNUSEDSIGNAL */
endmodule
