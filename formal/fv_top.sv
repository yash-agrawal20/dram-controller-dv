// fv_top: SymbiYosys harness for the Stage 8 proofs (spec section 8; docs/formal_report.md).
//
// DUT: mc_core (scheduler, bank FSMs, timing tracker, refresh, queues, age matrix, data path) in the reduced
// FORMAL profile (cfg/formal.yaml: 2 bank groups x 2 banks, small timing values, 4-entry queues). The AXI and
// APB front ends are replaced by free inputs:
//   * requests: rd_req_* and wr_req_* are free in every cycle (any request may arrive, any ID, address, length,
//     error flag, data and mask); mc_core's valid/ready ports have no stability rule to assume.
//   * configuration: CTRL and the policy registers are free but constant for the whole trace (written only while
//     idle, P7), so one proof covers every policy combination: FCFS / FR-FCFS, cap on / off, open / closed /
//     adaptive page, both address maps, postponing on / off. Per-bank refresh is off (no FORMAL bank without bank
//     groups; per-bank refresh stays a simulation result, LPDDR4). Timing registers hold their reset values.
//   * the response port: rsp_ready is free (in the LIVE job it may not stay low for more than RSP_STALL cycles).
//   * the DRAM: read data comes back like dram_model returns it (beat 0 sampled at RD + CL); rdata is free.
//   * reset: low in the first cycle, then high.
// Bound in by tb/sva/mc_bind.sv: dram_timing_checker (T, D, S rules, C03, C04) and mc_ctrl_checker (C01, C02,
// C05-C09). This file adds the bounded-liveness property (spec 8 item 3) and the spec 8 covers.
module fv_top
  import mc_cfg_pkg::*;
  import mc_pkg::*;
#(
  parameter int CAP_MAX   = 8,     // STARVE_CAP is free in 1..CAP_MAX
  parameter int LIVE_N    = 200,   // bounded-liveness limit (LIVE job)
  parameter int RSP_STALL = 2,     // LIVE job: longest run of rsp_ready low
  parameter int PROG_T    = 40     // LIVE job: head-of-line progress bound
)(
  input  logic                    clk,
  input  logic                    rst_n,
  input  ctrl_t                   ctrl_in,
  input  pol_t                    pol_in,
  input  logic                    rd_req_valid,
  input  logic [ID_W-1:0]         rd_req_id,
  input  logic [ADDR_BITS-1:0]    rd_req_addr,
  input  logic                    rd_req_err,
  input  logic [7:0]              rd_req_len,
  input  logic                    wr_req_valid,
  input  logic [ID_W-1:0]         wr_req_id,
  input  logic [ADDR_BITS-1:0]    wr_req_addr,
  input  logic [BURST_W-1:0]      wr_req_data,
  input  logic [BURST_BYTES-1:0]  wr_req_mask,
  input  logic                    rsp_ready,
  input  logic [DATA_W-1:0]       dram_rdata
);
  // ---------------- reset and constant configuration ----------------
  logic init = 1'b1;
  always_ff @(posedge clk) init <= 1'b0;
  always_comb if (init) assume (!rst_n);
  always_comb if (!init) assume (rst_n);

  ctrl_t ctrl_q;
  pol_t  pol_q;
  always_ff @(posedge clk) begin
    ctrl_q <= ctrl_in;
    pol_q  <= pol_in;
  end
  always_comb if (!init) assume (ctrl_in == ctrl_q && pol_in == pol_q);
  always_comb begin
    assume (!ctrl_in.refpb_en);
    assume (ctrl_in.page_policy != 2'd3);
    assume (pol_in.wm_lo < pol_in.wm_hi && pol_in.wm_hi <= (QIDX_W + 1)'(QDEPTH));
    assume (pol_in.starve_cap >= WAIT_W'(1) && pol_in.starve_cap <= WAIT_W'(CAP_MAX));
    assume (pol_in.adapt_k <= WAIT_W'(4));
  end

  // ---------------- DUT ----------------
  logic                    rd_req_ready, wr_req_ready, rsp_valid, rsp_err;
  logic [ID_W-1:0]         rsp_id;
  logic [7:0]              rsp_len;
  logic [BURST_W-1:0]      rsp_data;
  cmd_e                    dram_cmd;
  logic [BG_W-1:0]         dram_bg;
  logic [BANK_BITS-1:0]    dram_bank;
  logic [ROW_BITS-1:0]     dram_row;
  logic [COL_BITS-1:0]     dram_col;
  logic                    dram_wvalid, dram_rvalid;
  logic [DATA_W-1:0]       dram_wdata;
  logic [DATA_W/8-1:0]     dram_wmask;
  logic                    init_done, idle, drain_mode, err_ref_overflow, err_wr_late, err_rd_orphan;
  logic [QIDX_W:0]         rq_count, wq_count;
  ev_t                     ev;
  logic [DEBT_W-1:0]       ref_debt;
  bank_state_e             bank_state [N_BANKS];

  mc_core dut (
    .clk, .rst_n, .tim(TIMING_DEF), .ctrl(ctrl_q), .pol(pol_q),
    .rd_req_valid, .rd_req_ready, .rd_req_id, .rd_req_addr, .rd_req_err, .rd_req_len,
    .wr_req_valid, .wr_req_ready, .wr_req_id, .wr_req_addr, .wr_req_data, .wr_req_mask,
    .rsp_valid, .rsp_ready, .rsp_id, .rsp_err, .rsp_len, .rsp_data,
    .dram_cmd, .dram_bg, .dram_bank, .dram_row, .dram_col, .dram_wvalid, .dram_wdata, .dram_wmask,
    .dram_rvalid, .dram_rdata,
    .init_done, .idle, .drain_mode, .rq_count, .wq_count, .ev, .ref_debt, .err_ref_overflow, .err_wr_late,
    .err_rd_orphan, .bank_state);

  // ---------------- DRAM read data: beat 0 sampled at RD + CL (as dram_model) ----------------
  localparam int RW = CL_DEF + BURST_CLK - 1;
  logic [RW-1:0] rd_sr;
  always_ff @(posedge clk)
    if (!rst_n) rd_sr <= '0;
    else        rd_sr <= {rd_sr[RW-2:0], (dram_cmd == CMD_RD || dram_cmd == CMD_RDA)};
  assign dram_rvalid = |rd_sr[RW-1:CL_DEF-1];

  // ---------------- DUT error flags: never set ----------------
  always_comb if (rst_n) begin
    a_no_overflow: assert (!err_ref_overflow);
    a_no_wr_late:  assert (!err_wr_late);
    a_no_orphan:   assert (!err_rd_orphan);
  end

  // ---------------- bounded liveness (spec 8 item 3) ----------------
  // With the cap on (FR-FCFS) or in FCFS, no queued request waits more than LIVE_N cycles. Needs a response
  // port that does not stall forever: in the LIVE job rsp_ready is low for at most RSP_STALL cycles in a row.
`ifdef LIVE
  logic [3:0] stall;
  always_ff @(posedge clk) stall <= (!rst_n || rsp_ready) ? 4'd0 : stall + 4'd1;
  always_comb assume (stall < 4'(RSP_STALL));
  logic [WAIT_W-1:0] max_wait;
  always_comb begin
    max_wait = '0;
    for (int i = 0; i < QDEPTH; i++) begin
      if (dut.rq_valid[i] && dut.rq_wait[i] > max_wait) max_wait = dut.rq_wait[i];
      if (dut.wq_valid[i] && dut.wq_wait[i] > max_wait) max_wait = dut.wq_wait[i];
    end
  end
  always_comb if (rst_n && (!ctrl_q.sched_mode || ctrl_q.starve_en))
    a_live: assert (max_wait <= WAIT_W'(LIVE_N));
  // Head-of-line progress (the lemma under a_live): in head-of-line mode (FCFS, or the cap has fired) a request
  // leaves a queue at least every PROG_T cycles. With C02 (only the oldest is served) and at most 2 x QDEPTH
  // entries, every wait is then at most STARVE_CAP + 2 x QDEPTH x PROG_T.
  logic [7:0] prog;
  always_ff @(posedge clk)
    if (!rst_n || !dut.hol_mode || dut.rq_deq || dut.wq_deq || (dut.rq_valid == '0 && dut.wq_valid == '0))
      prog <= '0;
    else if (prog != '1) prog <= prog + 8'd1;
  always_comb if (rst_n) a_prog: assert (prog <= 8'(PROG_T));
`endif

  // ---------------- helper invariants (k-induction, docs/formal_report.md) ----------------
  // H_<rule>: the tracker's down-counter and the checker's "cycles since" counter agree. With e = cycles since
  // the last command of class A on the bus (0 when one is on the bus now) and X the gap the rule needs:
  //   e < X  ->  counter + e >= X - 1
  // The tracker loads X - 1 the cycle the bus shows A (it saw the command one cycle earlier) and counts down
  // with e counting up, so the relation carries over from cycle to cycle; and the scheduler issues B only when
  // the counter reads 0, which with the relation gives e >= X - 1, so the bus gap is >= X one cycle later.
`ifdef HELPERS
  localparam int X_WREC  = int'(TIMING_DEF.cwl) + BURST_CLK + int'(TIMING_DEF.twr);
  localparam int X_WTR_L = int'(TIMING_DEF.cwl) + BURST_CLK + int'(TIMING_DEF.twtr_l);
  localparam int X_WTR_S = int'(TIMING_DEF.cwl) + BURST_CLK + int'(TIMING_DEF.twtr_s);
  int busb;
  logic bus_act, bus_rd, bus_wr, bus_rda, bus_wra, bus_pre, bus_prea, bus_ref;
  always_comb begin
    busb     = int'(dram_bg) * N_BANK_PER_BG + int'(dram_bank);
    bus_act  = (dram_cmd == CMD_ACT);
    bus_rd   = (dram_cmd == CMD_RD) || (dram_cmd == CMD_RDA);
    bus_wr   = (dram_cmd == CMD_WR) || (dram_cmd == CMD_WRA);
    bus_rda  = (dram_cmd == CMD_RDA);
    bus_wra  = (dram_cmd == CMD_WRA);
    bus_pre  = (dram_cmd == CMD_PRE);
    bus_prea = (dram_cmd == CMD_PREA);
    bus_ref  = (dram_cmd == CMD_REF);
  end
  function automatic int e_of(input logic now, input logic [WAIT_W-1:0] s);
    return now ? 0 : int'(s);
  endfunction
  function automatic logic h(input int cnt, input int e, input int x);   // e < x -> cnt + e >= x - 1
    return (e >= x) || (cnt + e >= x - 1);
  endfunction

  logic [N_BANKS-1:0] h_bank, h_grp, h_rank;
  logic               h_ref, h_faw;
  always_comb begin
    for (int o = 0; o < N_BANKS; o++) begin
      int ea, er, ew, era, ewa, ep, epa, g;
      g   = o / N_BANK_PER_BG;
      ea  = e_of(bus_act && busb == o, dut.u_tchk.s_act[o]);
      er  = e_of(bus_rd  && busb == o, dut.u_tchk.s_rd[o]);
      ew  = e_of(bus_wr  && busb == o, dut.u_tchk.s_wr[o]);
      era = e_of(bus_rda && busb == o, dut.u_tchk.s_rda[o]);
      ewa = e_of(bus_wra && busb == o, dut.u_tchk.s_wra[o]);
      ep  = e_of(bus_pre && busb == o, dut.u_tchk.s_pre[o]);
      epa = e_of(bus_prea, dut.u_tchk.s_prea);
      h_bank[o] = h(int'(dut.u_tt.c_act[o]), ea,  int'(TIMING_DEF.trc))                            // T01
               && h(int'(dut.u_tt.c_rd[o]),  ea,  int'(TIMING_DEF.trcd_rd))                        // T02
               && h(int'(dut.u_tt.c_wr[o]),  ea,  int'(TIMING_DEF.trcd_wr))                        // T03
               && h(int'(dut.u_tt.c_pre[o]), ea,  int'(TIMING_DEF.tras))                           // T04
               && h(int'(dut.u_tt.c_act[o]), ep,  int'(TIMING_DEF.trp))                            // T05
               && h(int'(dut.u_tt.c_pre[o]), er,  int'(TIMING_DEF.trtp))                           // T06
               && h(int'(dut.u_tt.c_pre[o]), ew,  X_WREC)                                          // T07
               && h(int'(dut.u_tt.c_act[o]), era, int'(TIMING_DEF.trtp) + int'(TIMING_DEF.trp))    // T08
               && h(int'(dut.u_tt.c_act[o]), ewa, X_WREC + int'(TIMING_DEF.trp))                   // T09
               && h(int'(dut.u_tt.c_act[o]), epa, int'(TIMING_DEF.trpab));                         // T23
      h_grp[o]  = h(int'(dut.u_tt.g_act[g]), ea, int'(TIMING_DEF.trrd_l))                          // T10
               && h(int'(dut.u_tt.g_rd[g]),  er, int'(TIMING_DEF.tccd_l))                          // T11
               && h(int'(dut.u_tt.g_wr[g]),  ew, int'(TIMING_DEF.tccd_l))                          // T12
               && h(int'(dut.u_tt.g_rd[g]),  ew, X_WTR_L);                                         // T13
      h_rank[o] = h(int'(dut.u_tt.r_act), ea, int'(TIMING_DEF.trrd_s))                             // T14
               && h(int'(dut.u_tt.r_rd),  er, int'(TIMING_DEF.tccd_s))                             // T16
               && h(int'(dut.u_tt.r_wr),  er, int'(TIMING_DEF.trtw))                               // T19
               && h(int'(dut.u_tt.r_wr),  ew, int'(TIMING_DEF.tccd_s))                             // T17
               && h(int'(dut.u_tt.r_rd),  ew, X_WTR_S);                                            // T18
    end
    h_ref = h(int'(dut.u_tt.r_busy), e_of(bus_ref, dut.u_tchk.s_ref), int'(TIMING_DEF.trfc));      // T29
    // tFAW (T15): if the k-th most recent ACT on the bus is younger than tFAW, at least k + 1 of the tracker's
    // window slots still hold >= tFAW - 1 - its age.
    h_faw = 1'b1;
    for (int k = 0; k < 4; k++) begin
      int age, need, n;
      age  = bus_act ? ((k == 0) ? 0 : int'(dut.u_tchk.faw[k - 1])) : int'(dut.u_tchk.faw[k]);
      need = int'(TIMING_DEF.tfaw) - 1 - age;
      n = 0;
      for (int i = 0; i < 4; i++) if (int'(dut.u_tt.faw[i]) >= need) n++;
      if (age < int'(TIMING_DEF.tfaw) && n < k + 1) h_faw = 1'b0;
    end
  end
  always_comb if (rst_n) begin
    h_t_bank: assert (&h_bank);
    h_t_grp:  assert (&h_grp);
    h_t_rank: assert (&h_rank);
    h_t_ref:  assert (h_ref);
    h_t_faw:  assert (h_faw);
    // until init completes the bus has carried only MRS: no REF yet (T29 is checked against every command,
    // including the init MRS, which do not consult the tracker)
    h_t_init: assert (dut.init_done || (dut.u_tchk.s_ref == '1 && !bus_ref));
  end

  // Counter bounds (the spec's "counter <= its reset value" kind): each tracker counter is at most the
  // largest value any rule loads into it.
  localparam int M_PRE = (int'(TIMING_DEF.tras) > X_WREC ? int'(TIMING_DEF.tras) : X_WREC) - 1;   // tRTP is smaller
  localparam int M_ACT = X_WREC + int'(TIMING_DEF.trp) - 1;           // WRA -> ACT is the largest bank-ACT gap
  logic h_bound;
  always_comb begin
    h_bound = (int'(dut.u_tt.r_busy) <= int'(TIMING_DEF.trfc) - 1);
    for (int o = 0; o < N_BANKS; o++)
      h_bound = h_bound && (int'(dut.u_tt.c_pre[o]) <= M_PRE) && (int'(dut.u_tt.c_act[o]) <= M_ACT);
  end
  // Refresh: the checker's shadow count (C01) and the RTL's agree, timer and debt.
  always_comb if (rst_n) begin
    h_b_cnt:   assert (h_bound);
    h_r_timer: assert (dut.u_cchk.timer == dut.u_ref.timer);
    h_r_debt:  assert (dut.u_cchk.debt == 8'(dut.u_ref.debt));
  end

  // Write data path (wr_data FIFO, D02): d_j = due time of the j-th queued burst minus now (signed).
  //   h_w_ptr : write pointer = read pointer + count; active only with a burst queued; beat 0 when idle
  //   h_w_head: the head is due now or later when idle, and is exactly `beat` cycles past due while sending
  //   h_w_gap : queued bursts are at least one burst apart and none is due later than CWL - 1 cycles from now
  //   h_w_new : the newest queued burst is due CWL - 1 cycles after the most recent WR on the bus
  //   h_w_bus : the checker's expected-write-data bitmap equals the beats the FIFO will drive
  localparam int WFDN = WFD_DEPTH;
  localparam int LOOKN = 16;                 // dram_timing_checker LOOK in the FORMAL profile
  int  wd_d [WFDN];
  logic [WFDN-1:0] wd_v;
  logic h_w_ptr, h_w_head, h_w_gap, h_w_new, h_w_bus;
  always_comb begin
    int emin;
    logic [LOOKN-1:0] expect_b;
    for (int j = 0; j < WFDN; j++) begin
      int idx;
      logic signed [WAIT_W-1:0] dd;
      idx      = (int'(dut.u_wd.rp) + j) % WFDN;
      dd       = $signed(dut.u_wd.f_due[idx] - dut.u_wd.now);
      wd_d[j]  = int'(dd);
      wd_v[j]  = (j < int'(dut.u_wd.cnt));
    end
    h_w_ptr  = (int'(dut.u_wd.cnt) <= WFDN)
            && (int'(dut.u_wd.wp) == (int'(dut.u_wd.rp) + int'(dut.u_wd.cnt)) % WFDN)
            && (!dut.u_wd.active || dut.u_wd.cnt != 0)
            && (dut.u_wd.active || dut.u_wd.beat == 0)
            && (int'(dut.u_wd.beat) < BURST_CLK);
    h_w_head = !wd_v[0] || (dut.u_wd.active ? (wd_d[0] == -int'(dut.u_wd.beat)) : (wd_d[0] >= 0));
    h_w_gap  = 1'b1;
    for (int j = 0; j < WFDN; j++) begin
      if (wd_v[j] && wd_d[j] > int'(TIMING_DEF.cwl) - 1) h_w_gap = 1'b0;
      if (j + 1 < WFDN && wd_v[j + 1] && wd_d[j + 1] - wd_d[j] < BURST_CLK) h_w_gap = 1'b0;
    end
    emin = 1 << 20;
    if (bus_wr) emin = 0;
    else for (int o = 0; o < N_BANKS; o++)
      if (dut.u_tchk.s_wr[o] != '1 && int'(dut.u_tchk.s_wr[o]) < emin) emin = int'(dut.u_tchk.s_wr[o]);
    h_w_new = 1'b1;
    for (int j = 0; j < WFDN; j++)
      if (wd_v[j] && j == int'(dut.u_wd.cnt) - 1 && wd_d[j] != int'(TIMING_DEF.cwl) - 1 - emin) h_w_new = 1'b0;
    expect_b = '0;
    for (int i = 1; i < LOOKN; i++)
      for (int j = 0; j < WFDN; j++)
        if (wd_v[j] && i - 1 - wd_d[j] >= 0 && i - 1 - wd_d[j] < BURST_CLK) expect_b[i] = 1'b1;
    h_w_bus = 1'b1;
    for (int i = 1; i < LOOKN; i++)
      if ((dut.u_tchk.wbus[i] | dut.u_tchk.w_new[i]) != expect_b[i]) h_w_bus = 1'b0;
  end
  always_comb if (rst_n) begin
    h_w_ptr_a:  assert (h_w_ptr);
    h_w_head_a: assert (h_w_head);
    h_w_gap_a:  assert (h_w_gap);
    h_w_new_a:  assert (h_w_new);
    h_w_bus_a:  assert (h_w_bus);
  end

  // Read data path (rd_return, orphan flag). rd_sr[j] = an RD on the bus j + 1 cycles ago; its burst is still
  // to complete while j + 1 <= CL + burst - 1, i.e. for every bit of rd_sr.
  //   h_o_cnt : DRAM reads in flight = RDs in the pipeline (the bus now plus rd_sr)
  //   h_o_beat: the beat counter is the age of the oldest pending RD minus CL once its data has started
  //   h_o_gap : RDs in the pipeline are at least tCCD_S apart, and each one is no older than the most recent RD
  //             the checker saw on some bank (the link to the tracker's tCCD_S counter, h_t_rank)
  logic h_o_cnt, h_o_beat, h_o_gap;
  always_comb begin
    int n, last, oldest;
    n = bus_rd ? 1 : 0;
    oldest = -1;
    for (int j = 0; j < RW; j++) if (rd_sr[j]) begin n++; oldest = j + 1; end
    h_o_cnt  = (int'(dut.u_rr.dcnt) == n);
    h_o_beat = (oldest >= CL_DEF) ? (int'(dut.u_rr.beat) == oldest - CL_DEF) : (dut.u_rr.beat == '0);
    h_o_gap  = 1'b1;
    last = bus_rd ? 0 : -100;
    for (int j = 0; j < RW; j++) if (rd_sr[j]) begin
      logic seen;
      if (j + 1 - last < int'(TIMING_DEF.tccd_s)) h_o_gap = 1'b0;
      last = j + 1;
      seen = 1'b0;
      for (int o = 0; o < N_BANKS; o++) if (dut.u_tchk.s_rd[o] != '1 && int'(dut.u_tchk.s_rd[o]) <= j + 1) seen = 1'b1;
      if (!seen) h_o_gap = 1'b0;
    end
  end
  // h_o_order: virtual reads (forwarded / SLVERR) never stand at the head when a DRAM burst completes. With the
  // DRAM entries of the in-flight queue numbered oldest first and c_m = cycles until entry m's burst completes
  // (CL + burst - 1 minus its RD's age): at most c_0 virtual entries are ahead of the first, and at most
  // c_m - c_(m-1) - 1 between entries m - 1 and m (virtual entries drain one per cycle at the head).
  localparam int RFDN = 8;                   // rd_return RFD
  logic h_o_order;
  always_comb begin
    int ages [RW + 1];
    int na, v, m, prev_c, c;
    na = 0;
    for (int k = 0; k <= RW; k++) ages[k] = 0;
    for (int j = RW - 1; j >= 0; j--) if (rd_sr[j]) begin ages[na] = j + 1; na++; end
    if (bus_rd) na++;                          // its age is 0
    h_o_order = 1'b1;
    v = 0; m = 0; prev_c = -1;
    for (int p = 0; p < RFDN; p++) if (p < int'(dut.u_rr.qcnt)) begin
      if (dut.u_rr.q_virt[(int'(dut.u_rr.qr) + p) % RFDN]) v++;
      else begin
        c = (m < na) ? CL_DEF + BURST_CLK - 1 - ages[m] : 0;
        if (m >= na || v > c - prev_c - 1) h_o_order = 1'b0;
        prev_c = c; v = 0; m++;
      end
    end
    // virtual reads after the newest DRAM read were pushed one per cycle after it, so there are at most
    // as many as its age (its push was one cycle before its bus RD)
    if (m > 0 && v > RW - prev_c) h_o_order = 1'b0;
    // with no DRAM read left: those of the last burst plus one pushed as it completed, then one in, one out
    if (m == 0 && v > RW + 1) h_o_order = 1'b0;
  end
  // h_o_fifo: in-flight + buffered responses never exceed the credits, and both FIFOs' pointers match their counts
  logic h_o_fifo;
  int   n_dram_q;
  always_comb begin
    n_dram_q = 0;
    for (int p = 0; p < RFDN; p++)
      if (p < int'(dut.u_rr.qcnt) && !dut.u_rr.q_virt[(int'(dut.u_rr.qr) + p) % RFDN]) n_dram_q++;
  end
  assign h_o_fifo = (int'(dut.u_rr.qcnt) + int'(dut.u_rr.rcnt) <= RFDN)
                 && (int'(dut.u_rr.dcnt) == n_dram_q)
                 && (int'(dut.u_rr.qw) == (int'(dut.u_rr.qr) + int'(dut.u_rr.qcnt)) % RFDN)
                 && (int'(dut.u_rr.rw) == (int'(dut.u_rr.rr) + int'(dut.u_rr.rcnt)) % RFDN);
  // h_q_age: for every pair of queued entries the age matrix holds exactly one order, and the entry it calls
  // older has waited at least as long (saturated wait counters included; C09 checks the strict form).
  localparam int NQ = 2 * QDEPTH;
  logic h_q_age;
  always_comb begin
    h_q_age = 1'b1;
    for (int i = 0; i < NQ; i++)
      for (int k = 0; k < NQ; k++) begin
        logic vi, vk;
        logic [WAIT_W-1:0] wi, wk;
        vi = (i < QDEPTH) ? dut.rq_valid[i % QDEPTH] : dut.wq_valid[i % QDEPTH];
        vk = (k < QDEPTH) ? dut.rq_valid[k % QDEPTH] : dut.wq_valid[k % QDEPTH];
        wi = (i < QDEPTH) ? dut.rq_wait[i % QDEPTH]  : dut.wq_wait[i % QDEPTH];
        wk = (k < QDEPTH) ? dut.rq_wait[k % QDEPTH]  : dut.wq_wait[k % QDEPTH];
        if (i != k && vi && vk) begin
          if (dut.older[i][k] == dut.older[k][i]) h_q_age = 1'b0;
          if (dut.older[i][k] && wi < wk) h_q_age = 1'b0;
        end
      end
  end
  // h_s_open: the bank FSMs' open flags are the checker's open flags with the command now on the bus applied
  // (the FSMs see each command one cycle before the bus does)
  logic h_s_open;
  always_comb begin
    logic exp;
    h_s_open = 1'b1;
    for (int b = 0; b < N_BANKS; b++) begin
      exp = dut.u_tchk.open_q[b];
      if (bus_act && busb == b) exp = 1'b1;
      if ((bus_pre || bus_rda || bus_wra) && busb == b) exp = 1'b0;
      if (bus_prea) exp = 1'b0;
      if (dut.bank_open[b] != exp) h_s_open = 1'b0;
    end
  end
  // h_q_kind: a queued entry's kind matches its queue (set at enqueue: read queue reads, write queue writes;
  // the write queue's err is 0)
  logic h_q_kind;
  always_comb begin
    h_q_kind = 1'b1;
    for (int i = 0; i < QDEPTH; i++) begin
      if (dut.rq_valid[i] && dut.rq_entry[i].is_write) h_q_kind = 1'b0;
      if (dut.wq_valid[i] && (!dut.wq_entry[i].is_write || dut.wq_entry[i].err)) h_q_kind = 1'b0;
    end
  end
  // h_q_uniq: one enqueue per queue per cycle, so two entries of one queue never share an unsaturated wait
  logic h_q_uniq;
  always_comb begin
    h_q_uniq = 1'b1;
    for (int i = 0; i < QDEPTH; i++)
      for (int k = 0; k < QDEPTH; k++)
        if (i != k) begin
          if (dut.rq_valid[i] && dut.rq_valid[k] && dut.rq_wait[i] == dut.rq_wait[k] && dut.rq_wait[i] != '1)
            h_q_uniq = 1'b0;
          if (dut.wq_valid[i] && dut.wq_valid[k] && dut.wq_wait[i] == dut.wq_wait[k] && dut.wq_wait[i] != '1)
            h_q_uniq = 1'b0;
        end
  end
  // h_q_trans: the age order is transitive, so the scheduler's linear scan for the oldest entry finds it
  logic h_q_trans;
  always_comb begin
    logic [NQ-1:0] v;
    h_q_trans = 1'b1;
    for (int i = 0; i < NQ; i++) v[i] = (i < QDEPTH) ? dut.rq_valid[i % QDEPTH] : dut.wq_valid[i % QDEPTH];
    for (int i = 0; i < NQ; i++)
      for (int j = 0; j < NQ; j++)
        for (int k = 0; k < NQ; k++)
          if (v[i] && v[j] && v[k] && i != k && dut.older[i][j] && dut.older[j][k] && !dut.older[i][k])
            h_q_trans = 1'b0;
  end
  always_comb if (rst_n) begin
    h_q_age_a:   assert (h_q_age);
    h_q_trans_a: assert (h_q_trans);
    h_q_kind_a:  assert (h_q_kind);
    h_s_open_a:  assert (h_s_open);
    h_q_uniq_a:  assert (h_q_uniq);
    h_o_fifo_a:  assert (h_o_fifo);
    h_o_order_a: assert (h_o_order);
    h_o_cnt_a:  assert (h_o_cnt);
    h_o_beat_a: assert (h_o_beat);
    h_o_gap_a:  assert (h_o_gap);
  end
`endif

  // ---------------- spec 8 covers ----------------
  always_comb if (rst_n) begin
    c_hit:            cover (ev.hit);
    c_conflict:       cover (ev.conflict);
    c_ref_active:     cover ((dram_cmd == CMD_REF) && (rq_count != 0 || wq_count != 0));  // refresh with requests waiting
    c_cap_fires:      cover (ev.starve);
    c_drain:          cover (drain_mode);
    c_fwd:            cover (ev.fwd);
  end
endmodule
