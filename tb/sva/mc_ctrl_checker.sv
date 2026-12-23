// mc_ctrl_checker: SVA for the controller rules of docs/timing_rules.md that need the controller's
// queues (Stage 5): C01 refresh debt, C02 starvation cap, C05 per-ID read order. Bound into mc_core by
// tb/sva/mc_bind.sv. Same style as dram_timing_checker: Boolean properties under `disable iff`, a cover each.
//
// "Oldest" here comes from the queues' wait counters (cycles since each entry was queued), not from the
// scheduler's age matrix, so an ordering bug in the scheduler (BUG-001 was one) cannot hide from C02 or C05.
// Two entries can have equal waits only if a read and a write were queued in the same cycle; the read is
// then the older (plan decision D4).
//
// C01: refresh debt never exceeds REF_POSTPONE_MAX. The RTL counter saturates at the limit (and sets its
//      sticky overflow flag), so this checker keeps its own count: one refresh owed per tREFI (tREFIpb in
//      per-bank mode) from init, one paid per REF (REFpb) the scheduler issues. When the refresh mode changes
//      (CTRL, written only while idle), the interval in progress ends at its old length and the next one has
//      the new length (D8); a count restarted at the switch would owe up to 8 more REFpb than the
//      controller and fail falsely (found in the first sweep, docs/sva_checker.md).
//                                                               cover: the debt reaches the limit.
// C02: with FR-FCFS and the cap on, once the oldest entry has waited STARVE_CAP cycles, the scheduler serves
//      nothing else: every request it dequeues is the oldest, and every ACT or PRE it issues goes to the
//      oldest's bank. Refresh commands are exempt, and so is an adaptive-close PRE to a bank no queued
//      request wants (it delays no one).                        cover: a request served by the cap.
// C05: a read leaves the read queue (to DRAM or answered from the write buffer or with SLVERR) only when no
//      older read with the same AXI ID is still queued. rd_return keeps release order, so this is
//      response order per ID (P5).                              cover: a read released ahead of a younger
//                                                                  read of the same ID.
module mc_ctrl_checker
  import mc_cfg_pkg::*;
  import mc_pkg::*;
#(
  /* verilator lint_off UNUSEDPARAM */
  parameter int MAX_PRINT = 3        // simulation only
  /* verilator lint_on UNUSEDPARAM */
)(
  input logic                clk,
  input logic                rst_n,
  /* verilator lint_off UNUSEDSIGNAL */  // only some fields of these three are needed
  input ctrl_t               ctrl,
  input pol_t                pol,
  input logic [QDEPTH-1:0]   rq_valid,
  input req_t                rq_entry [QDEPTH],
  input logic [15:0]         rq_wait  [QDEPTH],
  input logic [QDEPTH-1:0]   wq_valid,
  input req_t                wq_entry [QDEPTH],
  input logic [15:0]         wq_wait  [QDEPTH],
  input cmd_e                s_cmd,        // the scheduler's choice (the bus shows it one cycle later)
  input logic [RIDX_W-1:0]   s_bidx,
  input logic                rq_deq,
  input logic                wq_deq,
  input logic [QIDX_W-1:0]   deq_idx,
  input logic                ref_active,
  input logic [N_BANKS-1:0]  bank_wanted,
  input logic                init_done,
  input timing_t             tim
  /* verilator lint_on UNUSEDSIGNAL */
);
  localparam int R_C01 = 0, R_C02 = 1, R_C05 = 2, NR = 3;

  // ---------------- the oldest entry, by wait counter ----------------
  logic              o_valid, o_wr;
  logic [QIDX_W-1:0] o_idx;
  logic [15:0]       o_wait;
  logic [RIDX_W-1:0] o_bank;
  always_comb begin
    o_valid = 1'b0; o_wr = 1'b0; o_idx = '0; o_wait = '0;
    for (int i = 0; i < QDEPTH; i++)
      if (rq_valid[i] && (!o_valid || rq_wait[i] > o_wait)) begin
        o_valid = 1'b1; o_wr = 1'b0; o_idx = QIDX_W'(i); o_wait = rq_wait[i];
      end
    for (int i = 0; i < QDEPTH; i++)              // strictly greater: on a tie the read stays the older
      if (wq_valid[i] && (!o_valid || wq_wait[i] > o_wait)) begin
        o_valid = 1'b1; o_wr = 1'b1; o_idx = QIDX_W'(i); o_wait = wq_wait[i];
      end
    o_bank = o_wr ? wq_entry[o_idx].bidx : rq_entry[o_idx].bidx;
  end

  logic starving, deq, deq_oldest, act_other, pre_other;
  always_comb begin
    starving   = ctrl.sched_mode && ctrl.starve_en && o_valid && (o_wait >= pol.starve_cap);
    deq        = rq_deq || wq_deq;
    deq_oldest = (rq_deq && !o_wr && deq_idx == o_idx) || (wq_deq && o_wr && deq_idx == o_idx);
    act_other  = (s_cmd == CMD_ACT) && !ref_active && (s_bidx != o_bank);
    pre_other  = (s_cmd == CMD_PRE) && !ref_active && (s_bidx != o_bank) && bank_wanted[s_bidx];
  end

  // ---------------- C05: per-ID release order ----------------
  logic older_same_id, younger_same_id;
  always_comb begin
    older_same_id   = 1'b0;
    younger_same_id = 1'b0;
    for (int i = 0; i < QDEPTH; i++)
      if (rq_valid[i] && QIDX_W'(i) != deq_idx && rq_entry[i].id == rq_entry[deq_idx].id) begin
        if (rq_wait[i] > rq_wait[deq_idx]) older_same_id   = 1'b1;
        else                               younger_same_id = 1'b1;
      end
  end

  // ---------------- C01: shadow refresh debt ----------------
  logic               pb_mode, tick, paid;
  logic [TW_WIDE-1:0] interval, timer;
  logic [7:0]         debt;
  always_comb begin
    pb_mode  = (REFPB_EN != 0) && ctrl.refpb_en;
    interval = pb_mode ? tim.trefipb : tim.trefi;
    tick     = init_done && (timer == '0);
    paid     = pb_mode ? (s_cmd == CMD_REFPB) : (s_cmd == CMD_REF);
  end
  always_ff @(posedge clk or negedge rst_n)
    if (!rst_n) begin
      timer <= '0;
      debt  <= '0;
    end else begin
      timer <= (!init_done || tick) ? interval - 1'b1 : timer - 1'b1;   // cycles to the next interval end
      if (tick && !paid && debt != 8'hFF)    debt <= debt + 1'b1;   // both in one cycle: unchanged
      else if (!tick && paid && debt != 0)   debt <= debt - 1'b1;
    end

  /* verilator lint_off UNUSEDSIGNAL */  // trig feeds the simulation statistics only
  logic [NR-1:0] trig;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [NR-1:0] bad, tight;
  always_comb begin
    trig[R_C01]  = 1'b1;
    bad[R_C01]   = int'(debt) > REF_POSTPONE_MAX;
    tight[R_C01] = int'(debt) == REF_POSTPONE_MAX;
    trig[R_C02]  = starving;
    bad[R_C02]   = starving && ((deq && !deq_oldest) || act_other || pre_other);
    tight[R_C02] = starving && deq && deq_oldest;
    trig[R_C05]  = rq_deq;
    bad[R_C05]   = rq_deq && older_same_id;
    tight[R_C05] = rq_deq && younger_same_id;
  end

`ifdef SYNTHESIS
  `define MC_CHK(ID) \
    a_``ID: assert property (@(posedge clk) disable iff (!rst_n) !bad[R_``ID]); \
    c_``ID: cover  property (@(posedge clk) disable iff (!rst_n) tight[R_``ID]);
`else
  `define MC_CHK(ID) \
    a_``ID: assert property (@(posedge clk) disable iff (!rst_n) !bad[R_``ID]) else fail(R_``ID); \
    c_``ID: cover  property (@(posedge clk) disable iff (!rst_n) tight[R_``ID]);
`endif
  `MC_CHK(C01) `MC_CHK(C02) `MC_CHK(C05)
  `undef MC_CHK

`ifndef SYNTHESIS
  int    n_trig [NR], n_fail [NR], n_tight [NR];
  int    n_fail_total;
  int    max_wait;                 // longest wait of the oldest entry while the cap was on (reported)
  int    max_debt;                 // largest shadow refresh debt (reported)
  string rname [NR];

  function automatic void clear_counts();
    for (int r = 0; r < NR; r++) begin n_trig[r] = 0; n_fail[r] = 0; n_tight[r] = 0; end
    n_fail_total = 0;
    max_wait = 0;
    max_debt = 0;
  endfunction

  function automatic void fail(input int r);
    n_fail[r]++;
    n_fail_total++;
    if (n_fail[r] <= MAX_PRINT)
      $display("SVA FAIL [%s] @%0t debt %0d oldest %s%0d wait %0d bank %0d; cmd %s bank %0d deq %0d/%0d idx %0d",
               rname[r], $time, debt, o_wr ? "w" : "r", o_idx, o_wait, o_bank, s_cmd.name(), s_bidx,
               rq_deq, wq_deq, deq_idx);
  endfunction

  initial begin
    rname = '{"C01", "C02", "C05"};
    clear_counts();
  end

  always @(posedge clk)
    if (rst_n) begin
      for (int r = 0; r < NR; r++) begin
        if (trig[r])  n_trig[r]++;
        if (tight[r]) n_tight[r]++;
      end
      if (ctrl.sched_mode && ctrl.starve_en && o_valid && int'(o_wait) > max_wait) max_wait = int'(o_wait);
      if (int'(debt) > max_debt) max_debt = int'(debt);
    end

  final begin
    for (int r = 0; r < NR; r++)
      $display("SVA_STAT %s trig %0d fail %0d cover %0d minslack -", rname[r], n_trig[r], n_fail[r], n_tight[r]);
    $display("SVA_STAT C02 max_wait %0d cap %0d", max_wait, pol.starve_cap);
    $display("SVA_STAT C01 max_debt %0d", max_debt);
    $display("SVA_SUMMARY: %0d controller assertion failure(s)", n_fail_total);
  end
`endif
endmodule
