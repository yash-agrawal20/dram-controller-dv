// timing_tracker: decides which commands are legal this cycle (plan decision P4).
//
// Every rule in docs/timing_rules.md "A -> B >= X" is held as an "earliest allowed" down-counter
// for command class B in the scope of the rule (bank / bank group / rank) [D2]:
//   - when A issues in cycle t, the counter is loaded with max(counter - 1, X - 1);
//   - it counts down to 0 and B is legal when it reads 0, i.e. from cycle t + X on.
// Where several rules constrain the same pair, the max() keeps the binding one. The tracker may be
// stricter than a rule (never looser): REFpb waits on the bank's ACT counter, which also holds tRC
// and the auto-precharge recovery, which the bank state already implies [D3].
//
// tFAW (T15) is a sliding window [D5]: four slot counters, each loaded with tFAW - 1 by one ACT.
// An ACT is legal only while a slot reads 0, i.e. while fewer than 4 ACTs are younger than tFAW.
// (A counter that resets every tFAW cycles is the classic broken version; mutant M-FAW.)
//
// Counter maxima (helper invariants for formal, Stage 8): a narrow counter never exceeds the
// largest gap loaded into it (at most 3 x 255 + BURST_CLK < 2^CNT_W); a wide one never exceeds
// max(tRFC, tRFCpb, tRC, tRPab, auto-precharge recovery) - 1.
module timing_tracker
  import mc_cfg_pkg::*;
  import mc_pkg::*;
(
  input  logic                clk,
  input  logic                rst_n,
  /* verilator lint_off UNUSEDSIGNAL */  // the bundle carries fields other blocks use
  input  timing_t             tim,
  /* verilator lint_on UNUSEDSIGNAL */
  // command issued this cycle (CMD_NOP when none)
  input  cmd_e                cmd,
  input  logic [RIDX_W-1:0]   cmd_bidx,
  // legal-this-cycle flags
  output logic [N_BANKS-1:0]  ok_act,
  output logic [N_BANKS-1:0]  ok_rd,
  output logic [N_BANKS-1:0]  ok_wr,
  output logic [N_BANKS-1:0]  ok_pre,
  output logic [N_BANKS-1:0]  ok_refpb,
  output logic                ok_prea,
  output logic                ok_ref,
  // status for the bank state machines (transient states are derived from these, [D6])
  output logic [N_BANKS-1:0]  act_wait,     // bank's ACT counter not yet 0 (precharging/refreshing)
  output logic [N_BANKS-1:0]  cas_wait,     // tRCD not yet elapsed (activating)
  output logic                rank_busy     // inside tRFC after an all-bank REF
);
  localparam integer WW = TW_WIDE;

  // ---- derived gaps (CNT_W bits: sums of up to four 8-bit fields plus BURST_CLK) ----
  logic [CNT_W-1:0] g_wr_pre, g_rda_act, g_wr_rd_l, g_wr_rd_s;
  logic [WW-1:0]    g_wra_act;
  assign g_wr_pre  = CNT_W'(tim.cwl) + CNT_W'(BURST_CLK) + CNT_W'(tim.twr);
  assign g_rda_act = CNT_W'(tim.trtp) + CNT_W'(tim.trp);
  assign g_wra_act = WW'(g_wr_pre) + WW'(tim.trp);
  assign g_wr_rd_l = CNT_W'(tim.cwl) + CNT_W'(BURST_CLK) + CNT_W'(tim.twtr_l);
  assign g_wr_rd_s = CNT_W'(tim.cwl) + CNT_W'(BURST_CLK) + CNT_W'(tim.twtr_s);

  // gap X -> load value X - 1 (X = 0 is treated as X = 1: no wait)
  function automatic logic [WW-1:0] lw(input logic [WW-1:0] x);
    return (x == 0) ? '0 : x - 1'b1;
  endfunction
  function automatic logic [CNT_W-1:0] ln(input logic [CNT_W-1:0] x);
    return (x == 0) ? '0 : x - 1'b1;
  endfunction
  function automatic logic [WW-1:0] maxw(input logic [WW-1:0] a, input logic [WW-1:0] b);
    return (a > b) ? a : b;
  endfunction
  function automatic logic [CNT_W-1:0] maxn(input logic [CNT_W-1:0] a, input logic [CNT_W-1:0] b);
    return (a > b) ? a : b;
  endfunction
  function automatic logic [WW-1:0] decw(input logic [WW-1:0] a);
    return (a != 0) ? a - 1'b1 : '0;
  endfunction
  function automatic logic [CNT_W-1:0] decn(input logic [CNT_W-1:0] a);
    return (a != 0) ? a - 1'b1 : '0;
  endfunction

  // ---- state ----
  logic [WW-1:0]    c_act  [N_BANKS];   // per bank: next ACT (also REFpb, REF readiness)
  logic [CNT_W-1:0] c_rd   [N_BANKS];   // per bank: next RD (tRCD_RD)
  logic [CNT_W-1:0] c_wr   [N_BANKS];   // per bank: next WR (tRCD_WR)
  logic [CNT_W-1:0] c_pre  [N_BANKS];   // per bank: next PRE (tRAS, tRTP, write recovery)
  logic [CNT_W-1:0] g_act  [N_BG];      // per bank group: next ACT (tRRD_L)
  logic [CNT_W-1:0] g_rd   [N_BG];      // per bank group: next RD (tCCD_L, WR->RD _L)
  logic [CNT_W-1:0] g_wr   [N_BG];      // per bank group: next WR (tCCD_L)
  logic [CNT_W-1:0] r_act;              // rank: next ACT / REFpb (tRRD_S)
  logic [CNT_W-1:0] r_rd;               // rank: next RD (tCCD_S, WR->RD _S)
  logic [CNT_W-1:0] r_wr;               // rank: next WR (tCCD_S, tRTW)
  logic [WW-1:0]    r_busy;             // rank: inside tRFC
  logic [CNT_W-1:0] faw    [4];         // tFAW window slots

  // ---- decode of the issued command ----
  logic is_act, is_pre, is_prea, is_rd_c, is_wr_c, is_rda, is_wra, is_ref, is_refpb;
  logic [BG_W-1:0] cbg;
  assign is_act   = (cmd == CMD_ACT);
  assign is_pre   = (cmd == CMD_PRE);
  assign is_prea  = (cmd == CMD_PREA);
  assign is_rd_c  = is_rd(cmd);
  assign is_wr_c  = is_wr(cmd);
  assign is_rda   = (cmd == CMD_RDA);
  assign is_wra   = (cmd == CMD_WRA);
  assign is_ref   = (cmd == CMD_REF);
  assign is_refpb = (cmd == CMD_REFPB);
  assign cbg      = bg_of(cmd_bidx);

  // first free tFAW slot
  logic       faw_free;
  logic [1:0] faw_sel;
  always_comb begin
    faw_free = 1'b0;
    faw_sel  = 2'd0;
    for (int i = 3; i >= 0; i--)
      if (faw[i] == 0) begin faw_free = 1'b1; faw_sel = 2'(i); end
  end

  // ---- next state (combinational), then a plain register stage ----
  logic [WW-1:0]    n_c_act [N_BANKS];
  logic [CNT_W-1:0] n_c_rd  [N_BANKS], n_c_wr [N_BANKS], n_c_pre [N_BANKS];
  logic [CNT_W-1:0] n_g_act [N_BG], n_g_rd [N_BG], n_g_wr [N_BG];
  logic [CNT_W-1:0] n_r_act, n_r_rd, n_r_wr;
  logic [WW-1:0]    n_r_busy;
  logic [CNT_W-1:0] n_faw   [4];

  always_comb begin
    // per bank
    for (int b = 0; b < N_BANKS; b++) begin
      logic hit;
      hit = (RIDX_W'(b) == cmd_bidx);
      n_c_act[b] = decw(c_act[b]); n_c_rd[b] = decn(c_rd[b]);
      n_c_wr[b]  = decn(c_wr[b]);  n_c_pre[b] = decn(c_pre[b]);
      if (hit && is_act) begin
        n_c_act[b] = maxw(n_c_act[b], lw(WW'(tim.trc)));            // T01
        n_c_rd[b]  = maxn(n_c_rd[b],  ln(CNT_W'(tim.trcd_rd)));     // T02
        n_c_wr[b]  = maxn(n_c_wr[b],  ln(CNT_W'(tim.trcd_wr)));     // T03
        n_c_pre[b] = maxn(n_c_pre[b], ln(CNT_W'(tim.tras)));        // T04
      end
      if (hit && is_pre)   n_c_act[b] = maxw(n_c_act[b], lw(WW'(tim.trp)));       // T05
      if (hit && is_rd_c)  n_c_pre[b] = maxn(n_c_pre[b], ln(CNT_W'(tim.trtp)));   // T06
      if (hit && is_wr_c)  n_c_pre[b] = maxn(n_c_pre[b], ln(g_wr_pre));           // T07
      if (hit && is_rda)   n_c_act[b] = maxw(n_c_act[b], lw(WW'(g_rda_act)));     // T08
      if (hit && is_wra)   n_c_act[b] = maxw(n_c_act[b], lw(g_wra_act));          // T09
      if (hit && is_refpb) n_c_act[b] = maxw(n_c_act[b], lw(tim.trfcpb));         // T30
      if (is_prea)         n_c_act[b] = maxw(n_c_act[b], lw(WW'(tim.trpab)));     // T23
    end
    // per bank group
    for (int g = 0; g < N_BG; g++) begin
      logic hit;
      hit = (BG_W'(g) == cbg);
      n_g_act[g] = decn(g_act[g]); n_g_rd[g] = decn(g_rd[g]); n_g_wr[g] = decn(g_wr[g]);
      if (hit && is_act)  n_g_act[g] = maxn(n_g_act[g], ln(CNT_W'(tim.trrd_l)));   // T10
      if (hit && is_rd_c) n_g_rd[g]  = maxn(n_g_rd[g],  ln(CNT_W'(tim.tccd_l)));   // T11
      if (hit && is_wr_c) begin
        n_g_wr[g] = maxn(n_g_wr[g], ln(CNT_W'(tim.tccd_l)));                       // T12
        n_g_rd[g] = maxn(n_g_rd[g], ln(g_wr_rd_l));                                // T13
      end
    end
    // rank
    n_r_act = decn(r_act); n_r_rd = decn(r_rd); n_r_wr = decn(r_wr); n_r_busy = decw(r_busy);
    if (is_act || is_refpb) n_r_act = maxn(n_r_act, ln(CNT_W'(tim.trrd_s)));       // T14, T32
    if (is_rd_c) begin
      n_r_rd = maxn(n_r_rd, ln(CNT_W'(tim.tccd_s)));                               // T16
      n_r_wr = maxn(n_r_wr, ln(CNT_W'(tim.trtw)));                                 // T19
    end
    if (is_wr_c) begin
      n_r_wr = maxn(n_r_wr, ln(CNT_W'(tim.tccd_s)));                               // T17
      n_r_rd = maxn(n_r_rd, ln(g_wr_rd_s));                                        // T18
    end
    if (is_ref) n_r_busy = maxw(n_r_busy, lw(tim.trfc));                           // T29
    // tFAW window (T15)
    for (int i = 0; i < 4; i++)
      n_faw[i] = (is_act && faw_free && faw_sel == 2'(i)) ? ln(CNT_W'(tim.tfaw)) : decn(faw[i]);
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      for (int b = 0; b < N_BANKS; b++) begin
        c_act[b] <= '0; c_rd[b] <= '0; c_wr[b] <= '0; c_pre[b] <= '0;
      end
      for (int g = 0; g < N_BG; g++) begin
        g_act[g] <= '0; g_rd[g] <= '0; g_wr[g] <= '0;
      end
      r_act <= '0; r_rd <= '0; r_wr <= '0; r_busy <= '0;
      for (int i = 0; i < 4; i++) faw[i] <= '0;
    end else begin
      c_act <= n_c_act; c_rd <= n_c_rd; c_wr <= n_c_wr; c_pre <= n_c_pre;
      g_act <= n_g_act; g_rd <= n_g_rd; g_wr <= n_g_wr;
      r_act <= n_r_act; r_rd <= n_r_rd; r_wr <= n_r_wr; r_busy <= n_r_busy;
      faw   <= n_faw;
    end
  end

  // ---- legal-this-cycle flags ----
  always_comb begin
    logic all_pre_ok, all_act_ok;
    all_pre_ok = 1'b1;
    all_act_ok = 1'b1;
    for (int b = 0; b < N_BANKS; b++) begin
      logic [BG_W-1:0] g;
      g = bg_of(RIDX_W'(b));
      ok_act[b]   = (c_act[b] == 0) && (g_act[g] == 0) && (r_act == 0) && faw_free && (r_busy == 0);
      ok_rd[b]    = (c_rd[b] == 0) && (g_rd[g] == 0) && (r_rd == 0) && (r_busy == 0);
      ok_wr[b]    = (c_wr[b] == 0) && (g_wr[g] == 0) && (r_wr == 0) && (r_busy == 0);
      ok_pre[b]   = (c_pre[b] == 0) && (r_busy == 0);
      ok_refpb[b] = (REFPB_EN != 0) && (c_act[b] == 0) && (r_act == 0) && (r_busy == 0);  // T30-T32
      act_wait[b] = (c_act[b] != 0);
      cas_wait[b] = (c_rd[b] != 0) || (c_wr[b] != 0);
      all_pre_ok  = all_pre_ok && (c_pre[b] == 0);
      all_act_ok  = all_act_ok && (c_act[b] == 0);
    end
    ok_prea   = all_pre_ok && (r_busy == 0);   // T20-T22 via the per-bank PRE counters
    ok_ref    = all_act_ok && (r_busy == 0);   // T24-T28, T33 via the per-bank ACT counters
    rank_busy = (r_busy != 0);
  end
endmodule
