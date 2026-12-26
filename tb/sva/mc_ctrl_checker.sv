// mc_ctrl_checker: SVA for the controller rules of docs/timing_rules.md that need the controller's
// queues (Stage 5): C01 refresh debt, C02 starvation cap, C05 per-ID read order; and, added by the Stage 7
// mutation run (docs/mutation_report.md), C06 urgent refresh, C07 per-bank refresh coverage, C08 row hits
// first, C09 age order. Bound into mc_core by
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
// C06: while the refresh is urgent (shadow debt at the limit, or any debt with postponing off), the scheduler
//      opens no row and issues no RD/WR for a request: in all-bank mode to any bank, in per-bank mode to the
//      bank being refreshed (round robin, D8). PRE is allowed (the refresh's own, or an adaptive close).
//      Killed M21, whose refresh was only delayed, never lost, so C01 alone missed it.
//                                                               cover: a request held back by the refresh.
// C07: per-bank mode: every bank is refreshed (REFpb to it, or REF) within (N_BANKS + 8 + 2) tREFIpb. Round
//      robin with a debt of at most 8 gives (N_BANKS + 8) intervals, plus 2 of margin. Counting starts at the
//      first interval end in per-bank mode: after a switch the all-bank interval in progress runs out first
//      (D8), and the banks are covered by the last REF until then. Killed M20 (bank 0 refreshed every time:
//      the debt was paid, so C01 was satisfied).          cover: a bank waited more than N_BANKS + 4 intervals.
// C08: FR-FCFS, outside head-of-line mode: the scheduler issues no ACT or PRE for a request while a row-hit
//      CAS (or a read answered without DRAM) is a candidate this cycle. White-box: it reads the scheduler's
//      candidate set, so it checks the pick, not the readiness. Killed M25.
//                                                               cover: a CAS picked over a ready ACT/PRE.
// C09: the age matrix agrees with the wait counters: of two queued entries, the one that has waited longer
//      is older; equal waits (a read and a write queued together) make the read older (D4). White-box.
//      Killed M27, which is invisible at the AXI ports (AXI orders no read against a write).
//                                                               cover: a read and a write queued together.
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
  input logic [WAIT_W-1:0]   rq_wait  [QDEPTH],
  input logic [QDEPTH-1:0]   wq_valid,
  input req_t                wq_entry [QDEPTH],
  input logic [WAIT_W-1:0]   wq_wait  [QDEPTH],
  input cmd_e                s_cmd,        // the scheduler's choice (the bus shows it one cycle later)
  input logic [RIDX_W-1:0]   s_bidx,
  input logic                rq_deq,
  input logic                wq_deq,
  input logic [QIDX_W-1:0]   deq_idx,
  input logic                ref_active,
  input logic [N_BANKS-1:0]  bank_wanted,
  input logic                init_done,
  input timing_t             tim,
  input logic                hol_mode,
  input logic [2*QDEPTH-1:0] cand,         // scheduler candidates this cycle (C08, white-box)
  input cmd_e                e_cmd [2*QDEPTH],
  input logic [2*QDEPTH-1:0] e_virt,
  input logic [2*QDEPTH-1:0] older [2*QDEPTH]   // age matrix (C09, white-box)
  /* verilator lint_on UNUSEDSIGNAL */
);
  localparam int R_C01 = 0, R_C02 = 1, R_C05 = 2, R_C06 = 3, R_C07 = 4, R_C08 = 5, R_C09 = 6, NR = 7;

  // ---------------- the oldest entry, by wait counter ----------------
  logic              o_valid, o_wr;
  logic [QIDX_W-1:0] o_idx;
  logic [WAIT_W-1:0] o_wait;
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

  // Saturated wait counters cannot order their entries (Stage 8, formal): when the oldest has saturated, any
  // saturated entry may be the true oldest, so C02 accepts any of them and their banks.
  logic starving, deq, deq_oldest, act_other, pre_other, o_sat;
  logic [N_BANKS-1:0] o_banks;
  always_comb begin
    o_sat   = o_valid && (o_wait == '1);
    o_banks = '0;
    o_banks[o_bank] = 1'b1;
    if (o_sat)
      for (int i = 0; i < QDEPTH; i++) begin
        if (rq_valid[i] && rq_wait[i] == '1) o_banks[rq_entry[i].bidx] = 1'b1;
        if (wq_valid[i] && wq_wait[i] == '1) o_banks[wq_entry[i].bidx] = 1'b1;
      end
    starving   = ctrl.sched_mode && ctrl.starve_en && o_valid && (o_wait >= pol.starve_cap);
    deq        = rq_deq || wq_deq;
    deq_oldest = (rq_deq && !o_wr && deq_idx == o_idx) || (wq_deq && o_wr && deq_idx == o_idx)
              || (o_sat && ((rq_deq && rq_wait[deq_idx] == '1) || (wq_deq && wq_wait[deq_idx] == '1)));
    act_other  = (s_cmd == CMD_ACT) && !ref_active && !o_banks[s_bidx];
    pre_other  = (s_cmd == CMD_PRE) && !ref_active && !o_banks[s_bidx] && bank_wanted[s_bidx];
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

  // ---------------- C06: urgent refresh holds requests back ----------------
  logic              urgent, req_cmd;
  logic [RIDX_W-1:0] pb_ptr;                       // shadow of the round-robin per-bank target
  always_comb begin
    urgent  = init_done && (int'(debt) >= REF_POSTPONE_MAX || (!ctrl.ref_postpone_en && debt != 0));
    req_cmd = !ref_active && (s_cmd == CMD_ACT || is_cas(s_cmd)) && (!pb_mode || s_bidx == pb_ptr);
  end

  // ---------------- C07: every bank refreshed in per-bank mode ----------------
  localparam int GAP_W = 32;
  logic [GAP_W-1:0] since [N_BANKS];
  logic [GAP_W-1:0] gap_lim, gap_tight, gap_max_now;
  logic             pb_q, pb_armed, gap_bad, gap_long;
  always_comb begin
    gap_lim     = GAP_W'(N_BANKS + REF_POSTPONE_MAX + 2) * GAP_W'(tim.trefipb);
    gap_tight   = GAP_W'(N_BANKS + 4) * GAP_W'(tim.trefipb);
    gap_max_now = '0;
    for (int b = 0; b < N_BANKS; b++) if (since[b] > gap_max_now) gap_max_now = since[b];
    gap_bad     = pb_armed && gap_max_now > gap_lim;
    gap_long    = pb_armed && gap_max_now > gap_tight;
  end
  always_ff @(posedge clk or negedge rst_n)
    if (!rst_n) begin
      pb_q     <= 1'b0;
      pb_armed <= 1'b0;
      pb_ptr   <= '0;
      for (int b = 0; b < N_BANKS; b++) since[b] <= '0;
    end else begin
      pb_q <= pb_mode;
      if (!init_done || !pb_mode || !pb_q) pb_armed <= 1'b0;   // off, or the cycle of a switch into per-bank
      else if (tick)                       pb_armed <= 1'b1;   // first interval end in per-bank mode
      if (s_cmd == CMD_REFPB) pb_ptr <= (s_bidx == RIDX_W'(N_BANKS - 1)) ? '0 : s_bidx + 1'b1;
      for (int b = 0; b < N_BANKS; b++)
        if (!pb_armed || s_cmd == CMD_REF || (s_cmd == CMD_REFPB && s_bidx == RIDX_W'(b)))
          since[b] <= '0;
        else if (since[b] != '1)
          since[b] <= since[b] + 1'b1;
    end

  // ---------------- C08: row hits first (white-box) ----------------
  logic hit_cand, open_cmd;
  always_comb begin
    hit_cand = 1'b0;
    for (int i = 0; i < 2 * QDEPTH; i++) if (cand[i] && (e_virt[i] || is_cas(e_cmd[i]))) hit_cand = 1'b1;
    open_cmd = init_done && !hol_mode && !ref_active && (s_cmd == CMD_ACT || s_cmd == CMD_PRE);
  end
  logic other_cand;
  always_comb begin
    other_cand = 1'b0;
    for (int i = 0; i < 2 * QDEPTH; i++) if (cand[i] && !e_virt[i] && !is_cas(e_cmd[i])) other_cand = 1'b1;
  end

  // ---------------- C09: age matrix against wait counters (white-box) ----------------
  logic age_bad, same_cycle;
  always_comb begin
    age_bad    = 1'b0;
    same_cycle = 1'b0;
    for (int i = 0; i < 2 * QDEPTH; i++)
      for (int k = 0; k < 2 * QDEPTH; k++) begin
        logic        vi, vk, wi_rd;
        logic [WAIT_W-1:0] wi, wk;
        vi    = (i < QDEPTH) ? rq_valid[i % QDEPTH] : wq_valid[i % QDEPTH];
        vk    = (k < QDEPTH) ? rq_valid[k % QDEPTH] : wq_valid[k % QDEPTH];
        wi    = (i < QDEPTH) ? rq_wait[i % QDEPTH]  : wq_wait[i % QDEPTH];
        wk    = (k < QDEPTH) ? rq_wait[k % QDEPTH]  : wq_wait[k % QDEPTH];
        wi_rd = (i < QDEPTH) && (k >= QDEPTH);
        if (i != k && vi && vk && wi != '1 && wk != '1) begin
          if ((wi > wk || (wi == wk && wi_rd)) && !(older[i][k] && !older[k][i])) age_bad = 1'b1;
          if (wi == wk && wi_rd) same_cycle = 1'b1;
        end
      end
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
    trig[R_C06]  = urgent;
    bad[R_C06]   = urgent && req_cmd;
    tight[R_C06] = urgent && !ref_active && (s_cmd == CMD_NOP || s_cmd == CMD_PRE) && bank_wanted != '0;
    trig[R_C07]  = pb_armed;
    bad[R_C07]   = gap_bad;
    tight[R_C07] = gap_long;
    trig[R_C08]  = open_cmd || (init_done && !hol_mode && is_cas(s_cmd));
    bad[R_C08]   = open_cmd && hit_cand;
    tight[R_C08] = init_done && !hol_mode && is_cas(s_cmd) && other_cand;
    trig[R_C09]  = 1'b1;
    bad[R_C09]   = age_bad;
    tight[R_C09] = same_cycle;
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
  `MC_CHK(C01) `MC_CHK(C02) `MC_CHK(C05) `MC_CHK(C06) `MC_CHK(C07) `MC_CHK(C08) `MC_CHK(C09)
  `undef MC_CHK

`ifndef SYNTHESIS
  int    n_trig [NR], n_fail [NR], n_tight [NR];
  int    n_fail_total;
  int    max_wait;                 // longest wait of the oldest entry while the cap was on (reported)
  int    max_debt;                 // largest shadow refresh debt (reported)
  longint max_gap;                 // longest per-bank refresh gap in per-bank mode, cycles (reported)
  string rname [NR];

  function automatic void clear_counts();
    for (int r = 0; r < NR; r++) begin n_trig[r] = 0; n_fail[r] = 0; n_tight[r] = 0; end
    n_fail_total = 0;
    max_wait = 0;
    max_debt = 0;
    max_gap  = 0;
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
    rname = '{"C01", "C02", "C05", "C06", "C07", "C08", "C09"};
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
      if (pb_armed && longint'(gap_max_now) > max_gap) max_gap = longint'(gap_max_now);
    end

  final begin
    for (int r = 0; r < NR; r++)
      $display("SVA_STAT %s trig %0d fail %0d cover %0d minslack -", rname[r], n_trig[r], n_fail[r], n_tight[r]);
    $display("SVA_STAT C02 max_wait %0d cap %0d", max_wait, pol.starve_cap);
    $display("SVA_STAT C01 max_debt %0d", max_debt);
    $display("SVA_STAT C07 max_gap %0d trefipb %0d", max_gap, tim.trefipb);
    $display("SVA_SUMMARY: %0d controller assertion failure(s)", n_fail_total);
  end
`endif
endmodule
