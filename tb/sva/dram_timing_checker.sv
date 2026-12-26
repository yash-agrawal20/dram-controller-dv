// dram_timing_checker: SVA checker on the DRAM command bus (Stage 5).
//
// One assertion (a_<ID>) and one cover (c_<ID>) per rule of docs/timing_rules.md that a command bus can show:
// T01-T33, D01-D03, S01-S06, C03, C04. The controller rules C01, C02, C05 need the controller's queues and
// are in mc_ctrl_checker. Bind it on any command bus (tb/sva/mc_bind.sv binds it into mc_core); the model
// self-test also instantiates it directly, as the negative control.
//
// Independent of the DRAM model: no queues, no strings, no time stamps. Each command kind keeps a saturating
// "cycles since" counter per bank (and per rank), so the logic is synthesizable and Stage 8 proves these
// same assertions. Every property is a plain Boolean under `disable iff` (the subset both Verilator and
// yosys-slang accept):  a_<ID>: !(trigger) || ok.
//
// Timing rules: on the trigger, `sl` is the slack of the binding pair, i.e. the smallest
// (cycles since the earlier command - minimum gap) over the pairs the rule covers. a_<ID> requires sl >= 0.
// c_<ID> covers sl == 0: the controller issued the command at exactly the minimum gap, so an off-by-one in
// the controller or in this checker would show. State and data rules cover their trigger (see `tight`).
//
// Rule partition (same as dram_model, so one wrong gap fires one rule): a same-bank-group pair is checked
// against the _L rule only and a different-group pair against the _S rule only; without bank groups only the
// _S rules apply; T34 (REF -> REFpb) is T29. Cycle convention as the model: the bus is sampled on each rising
// edge, and a command sampled at edge t with an earlier one at edge t0 has gap t - t0.
//
// Data bus: two bitmaps hold the cycles ahead (bit k = edge t + k) at which read and write data are due.
// D01: rvalid from the DRAM exactly at those read cycles (off with CHECK_RDATA = 0, e.g. in formal, where
// rvalid is not driven by a DRAM). D02: wvalid exactly at the write cycles. D03: a new burst must not overlap
// one already due. Overlapping write bursts are D03 only; the model also reports D02 there, because it
// expects one burst's beats after the other (docs/sva_checker.md).
module dram_timing_checker
  import mc_cfg_pkg::*;
  import mc_pkg::*;
#(
  parameter bit CHECK_RDATA = 1'b1,
  /* verilator lint_off UNUSEDPARAM */
  parameter int MAX_PRINT   = 3      // failures printed per rule; all are counted (simulation only)
  /* verilator lint_on UNUSEDPARAM */
)(
  input logic                 clk,
  input logic                 rst_n,
  /* verilator lint_off UNUSEDSIGNAL */  // tREFI, tREFIpb: refresh rate is the controller checker's
  input timing_t              tim,
  /* verilator lint_on UNUSEDSIGNAL */
  input cmd_e                 cmd,
  input logic [BG_W-1:0]      bg,
  input logic [BANK_BITS-1:0] bank,
  input logic                 wvalid,
  input logic                 rvalid
);
  // ---------------- rule numbering ----------------
  localparam int R_T01 = 0,  R_T02 = 1,  R_T03 = 2,  R_T04 = 3,  R_T05 = 4,  R_T06 = 5,  R_T07 = 6,
                 R_T08 = 7,  R_T09 = 8,  R_T10 = 9,  R_T11 = 10, R_T12 = 11, R_T13 = 12, R_T14 = 13,
                 R_T15 = 14, R_T16 = 15, R_T17 = 16, R_T18 = 17, R_T19 = 18, R_T20 = 19, R_T21 = 20,
                 R_T22 = 21, R_T23 = 22, R_T24 = 23, R_T25 = 24, R_T26 = 25, R_T27 = 26, R_T28 = 27,
                 R_T29 = 28, R_T30 = 29, R_T31 = 30, R_T32 = 31, R_T33 = 32,
                 R_D01 = 33, R_D02 = 34, R_D03 = 35,
                 R_S01 = 36, R_S02 = 37, R_S03 = 38, R_S04 = 39, R_S05 = 40, R_S06 = 41,
                 R_C03 = 42, R_C04 = 43;
  localparam int NR    = 44;
  localparam int N_TIM = 33;               // R_T01 .. R_T33 are timing rules (slack based)

  localparam int CW    = WAIT_W;           // "cycles since" counters (16; 8 in the FORMAL profile)
  localparam logic [CW-1:0] NEVER = '1;    // saturated: no such command yet, or long enough ago
  localparam int BIG   = 1 << 20;          // slack when no earlier command constrains the rule
`ifdef MC_PROFILE_FORMAL
  localparam int LOOK  = 16;               // data-bus lookahead; CL/CWL + burst must fit (a_CFG)
`else
  localparam int LOOK  = 64;               // data-bus lookahead; CL/CWL + burst must fit (a_CFG)
`endif
  localparam logic [LOOK-1:0] BMASK = LOOK'((64'd1 << BURST_CLK) - 64'd1);

  // ---------------- state ----------------
  logic [CW-1:0]   s_act [N_BANKS], s_rd [N_BANKS], s_wr [N_BANKS], s_rda [N_BANKS], s_wra [N_BANKS];
  logic [CW-1:0]   s_pre [N_BANKS], s_refpb [N_BANKS];
  logic [CW-1:0]   s_prea, s_ref, s_mrs, s_rst;
  logic [CW-1:0]   faw [4];                // ages of the last 4 ACTs, faw[0] the most recent (T15)
  logic [N_BANKS-1:0] open_q;
  logic [7:0]      n_mrs;
  logic            init_q;
  logic [LOOK-1:0] rbus, wbus;

  function automatic logic [CW-1:0] inc(input logic [CW-1:0] s);
    return (s == NEVER) ? NEVER : s + 1'b1;
  endfunction

  // slack of one pair: cycles since the earlier command minus the minimum gap
  function automatic int slack(input logic [CW-1:0] s, input int need);
    return (s == NEVER) ? BIG : int'(s) - need;
  endfunction

  function automatic int min2(input int a, input int b);
    return (a < b) ? a : b;
  endfunction

  // ---------------- decode ----------------
  int b, g;
  logic is_act, is_rdc, is_wrc, is_pre, is_prea, is_ref, is_refpb, is_mrs, is_any;
  logic init_now;
  int   wrec, wtr_l, wtr_s;
  logic [LOOK-1:0] r_new, w_new;
  logic [$clog2(LOOK)-1:0] cl_m1, cwl_m1;     // lookahead index of the cycle just before a new burst (a_CFG: < LOOK)

  always_comb begin
    b = (HAS_BG != 0) ? int'(bg) * N_BANK_PER_BG + int'(bank) : int'(bank);
    if (b >= N_BANKS) b = N_BANKS - 1;               // out-of-range fields: S06 reports them; index safely
    g = (HAS_BG != 0) ? b / N_BANK_PER_BG : 0;
    is_act   = (cmd == CMD_ACT);
    is_rdc   = (cmd == CMD_RD)  || (cmd == CMD_RDA);
    is_wrc   = (cmd == CMD_WR)  || (cmd == CMD_WRA);
    is_pre   = (cmd == CMD_PRE);
    is_prea  = (cmd == CMD_PREA);
    is_ref   = (cmd == CMD_REF);
    is_refpb = (cmd == CMD_REFPB);
    is_mrs   = (cmd == CMD_MRS);
    is_any   = (cmd != CMD_NOP);
    wrec     = int'(tim.cwl) + BURST_CLK + int'(tim.twr);          // WR -> PRE
    wtr_l    = int'(tim.cwl) + BURST_CLK + int'(tim.twtr_l);       // WR -> RD, same group
    wtr_s    = int'(tim.cwl) + BURST_CLK + int'(tim.twtr_s);       // WR -> RD, other group
    // init completes tZQinit after the last init MRS (S05); the command on that edge is already legal
    init_now = init_q || (int'(n_mrs) >= INIT_N_MRS && int'(s_mrs) >= INIT_T_ZQINIT);
    cl_m1    = $clog2(LOOK)'(tim.cl - 1'b1);
    cwl_m1   = $clog2(LOOK)'(tim.cwl - 1'b1);
    r_new    = is_rdc ? (BMASK << tim.cl)  : '0;
    w_new    = is_wrc ? (BMASK << tim.cwl) : '0;
  end

  // ---------------- per-rule trigger, slack, failure, cover ----------------
  logic [NR-1:0] trig, bad, tight;
  int            sl [NR];

  always_comb begin
    for (int r = 0; r < NR; r++) begin
      trig[r] = 1'b0; sl[r] = BIG; bad[r] = 1'b0; tight[r] = 1'b0;
    end

    // ---- timing: bank scope ----
    trig[R_T01] = is_act;  sl[R_T01] = slack(s_act[b], int'(tim.trc));
    trig[R_T02] = is_rdc;  sl[R_T02] = slack(s_act[b], int'(tim.trcd_rd));
    trig[R_T03] = is_wrc;  sl[R_T03] = slack(s_act[b], int'(tim.trcd_wr));
    trig[R_T04] = is_pre;  sl[R_T04] = slack(s_act[b], int'(tim.tras));
    trig[R_T05] = is_act;  sl[R_T05] = slack(s_pre[b], int'(tim.trp));
    trig[R_T06] = is_pre;  sl[R_T06] = slack(s_rd[b],  int'(tim.trtp));
    trig[R_T07] = is_pre;  sl[R_T07] = slack(s_wr[b],  wrec);
    trig[R_T08] = is_act;  sl[R_T08] = slack(s_rda[b], int'(tim.trtp) + int'(tim.trp));
    trig[R_T09] = is_act;  sl[R_T09] = slack(s_wra[b], wrec + int'(tim.trp));

    // ---- timing: bank group and rank scope, ACT ----
    trig[R_T10] = is_act && (HAS_BG != 0);
    trig[R_T14] = is_act;
    trig[R_T15] = is_act;  sl[R_T15] = slack(faw[3], int'(tim.tfaw));
    trig[R_T23] = is_act;  sl[R_T23] = slack(s_prea, int'(tim.trpab));
    for (int o = 0; o < N_BANKS; o++) if (o != b) begin
      if (HAS_BG != 0 && o / N_BANK_PER_BG == g) sl[R_T10] = min2(sl[R_T10], slack(s_act[o], int'(tim.trrd_l)));
      else                                       sl[R_T14] = min2(sl[R_T14], slack(s_act[o], int'(tim.trrd_s)));
    end

    // ---- RD / WR: same group (_L) or other group (_S); without groups every bank is "other" ----
    trig[R_T11] = is_rdc && (HAS_BG != 0);
    trig[R_T13] = is_rdc && (HAS_BG != 0);
    trig[R_T16] = is_rdc;
    trig[R_T18] = is_rdc;
    trig[R_T12] = is_wrc && (HAS_BG != 0);
    trig[R_T17] = is_wrc;
    trig[R_T19] = is_wrc;
    for (int o = 0; o < N_BANKS; o++) begin
      if (HAS_BG != 0 && o / N_BANK_PER_BG == g) begin
        sl[R_T11] = min2(sl[R_T11], slack(s_rd[o], int'(tim.tccd_l)));
        sl[R_T13] = min2(sl[R_T13], slack(s_wr[o], wtr_l));
        sl[R_T12] = min2(sl[R_T12], slack(s_wr[o], int'(tim.tccd_l)));
      end else begin
        sl[R_T16] = min2(sl[R_T16], slack(s_rd[o], int'(tim.tccd_s)));
        sl[R_T18] = min2(sl[R_T18], slack(s_wr[o], wtr_s));
        sl[R_T17] = min2(sl[R_T17], slack(s_wr[o], int'(tim.tccd_s)));
      end
      sl[R_T19] = min2(sl[R_T19], slack(s_rd[o], int'(tim.trtw)));
    end

    // ---- PREA, REF (rank) ----
    trig[R_T20] = is_prea;
    trig[R_T21] = is_prea;
    trig[R_T22] = is_prea;
    trig[R_T24] = is_ref;
    trig[R_T25] = is_ref;
    trig[R_T27] = is_ref;
    trig[R_T28] = is_ref;
    trig[R_T26] = is_ref;  sl[R_T26] = slack(s_prea, int'(tim.trpab));
    trig[R_T33] = is_ref && (REFPB_EN != 0);
    for (int o = 0; o < N_BANKS; o++) begin
      sl[R_T20] = min2(sl[R_T20], slack(s_act[o], int'(tim.tras)));
      sl[R_T21] = min2(sl[R_T21], slack(s_rd[o],  int'(tim.trtp)));
      sl[R_T22] = min2(sl[R_T22], slack(s_wr[o],  wrec));
      sl[R_T24] = min2(sl[R_T24], slack(s_act[o], int'(tim.trc)));
      sl[R_T25] = min2(sl[R_T25], slack(s_pre[o], int'(tim.trp)));
      sl[R_T27] = min2(sl[R_T27], slack(s_rda[o], int'(tim.trtp) + int'(tim.trp)));
      sl[R_T28] = min2(sl[R_T28], slack(s_wra[o], wrec + int'(tim.trp)));
      sl[R_T33] = min2(sl[R_T33], slack(s_refpb[o], int'(tim.trfcpb)));
    end

    // ---- T29 (and T34): nothing within tRFC of a REF ----
    trig[R_T29] = is_any;  sl[R_T29] = slack(s_ref, int'(tim.trfc));

    // ---- per-bank refresh (profiles with refpb) ----
    if (REFPB_EN != 0) begin
      trig[R_T30] = is_act || is_refpb;  sl[R_T30] = slack(s_refpb[b], int'(tim.trfcpb));
      trig[R_T31] = is_refpb;            sl[R_T31] = slack(s_pre[b], int'(tim.trp));
      trig[R_T32] = is_act || is_refpb;
      for (int o = 0; o < N_BANKS; o++) if (o != b)
        sl[R_T32] = min2(sl[R_T32], is_act ? slack(s_refpb[o], int'(tim.trrd_s)) : slack(s_act[o], int'(tim.trrd_s)));
    end

    for (int r = 0; r < N_TIM; r++) begin
      bad[r]   = trig[r] && (sl[r] < 0);
      tight[r] = trig[r] && (sl[r] == 0);
    end

    // ---- data bus ----
    trig[R_D01]  = (CHECK_RDATA != 0);
    bad[R_D01]   = trig[R_D01] && (rvalid != rbus[0]);
    tight[R_D01] = trig[R_D01] && is_rdc && rbus[cl_m1];                  // read bursts back to back
    trig[R_D02]  = 1'b1;
    bad[R_D02]   = (wvalid != wbus[0]);
    tight[R_D02] = is_wrc && wbus[cwl_m1];                                // write bursts back to back
    trig[R_D03]  = is_rdc || is_wrc;
    bad[R_D03]   = |((rbus | wbus) & (r_new | w_new));
    tight[R_D03] = (is_rdc && wbus[cl_m1]) || (is_wrc && rbus[cwl_m1]);   // turnaround, no gap

    // ---- state ----
    trig[R_S01]  = is_act;   bad[R_S01] = is_act && open_q[b];
    trig[R_S02]  = is_rdc || is_wrc;   bad[R_S02] = trig[R_S02] && !open_q[b];
    trig[R_S03]  = is_ref;   bad[R_S03] = is_ref && (|open_q);
    trig[R_S04]  = is_refpb; bad[R_S04] = is_refpb && ((REFPB_EN == 0) || open_q[b]);
    trig[R_S05]  = is_any && !init_now;
    bad[R_S05]   = trig[R_S05] && (!is_mrs
                                   || (n_mrs == 0 && int'(s_rst) < INIT_T_RESET_WAIT)
                                   || (n_mrs != 0 && int'(s_mrs) < INIT_T_MRD));
    trig[R_S06]  = is_act || is_rdc || is_wrc || is_pre || is_refpb;
    bad[R_S06]   = trig[R_S06] && ((HAS_BG == 0 && bg != '0) || int'(bank) >= N_BANK_PER_BG);
    trig[R_C03]  = is_pre;   bad[R_C03] = is_pre && !open_q[b];
    trig[R_C04]  = 1'b1;     bad[R_C04] = (4'(cmd) > 4'(CMD_MRS));
    for (int r = R_S01; r <= R_C04; r++) tight[r] = trig[r];
    tight[R_S05] = init_now && !init_q;                                   // init completes
    tight[R_S06] = trig[R_S06] && (b == N_BANKS - 1);                     // highest bank index used
    tight[R_C04] = is_mrs;                                                // the highest encoding
  end

  // ---------------- state update ----------------
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      for (int i = 0; i < N_BANKS; i++) begin
        s_act[i] <= NEVER; s_rd[i] <= NEVER; s_wr[i] <= NEVER; s_rda[i] <= NEVER; s_wra[i] <= NEVER;
        s_pre[i] <= NEVER; s_refpb[i] <= NEVER;
      end
      for (int k = 0; k < 4; k++) faw[k] <= NEVER;
      s_prea <= NEVER; s_ref <= NEVER; s_mrs <= NEVER; s_rst <= '0;
      open_q <= '0; n_mrs <= '0; init_q <= 1'b0; rbus <= '0; wbus <= '0;
    end else begin
      for (int i = 0; i < N_BANKS; i++) begin
        s_act[i] <= inc(s_act[i]); s_rd[i] <= inc(s_rd[i]); s_wr[i] <= inc(s_wr[i]);
        s_rda[i] <= inc(s_rda[i]); s_wra[i] <= inc(s_wra[i]); s_pre[i] <= inc(s_pre[i]);
        s_refpb[i] <= inc(s_refpb[i]);
      end
      s_prea <= inc(s_prea); s_ref <= inc(s_ref); s_mrs <= inc(s_mrs); s_rst <= inc(s_rst);
      if (is_act) begin
        faw[0] <= 1;
        for (int k = 1; k < 4; k++) faw[k] <= inc(faw[k - 1]);
      end else
        for (int k = 0; k < 4; k++) faw[k] <= inc(faw[k]);
      case (cmd)
        CMD_ACT:   begin s_act[b] <= 1; open_q[b] <= 1'b1; end
        CMD_RD:    s_rd[b] <= 1;
        CMD_RDA:   begin s_rd[b] <= 1; s_rda[b] <= 1; open_q[b] <= 1'b0; end
        CMD_WR:    s_wr[b] <= 1;
        CMD_WRA:   begin s_wr[b] <= 1; s_wra[b] <= 1; open_q[b] <= 1'b0; end
        CMD_PRE:   begin s_pre[b] <= 1; open_q[b] <= 1'b0; end
        CMD_PREA:  begin s_prea <= 1; open_q <= '0; end
        CMD_REF:   s_ref <= 1;
        CMD_REFPB: s_refpb[b] <= 1;
        CMD_MRS:   begin s_mrs <= 1; if (n_mrs != 8'hFF) n_mrs <= n_mrs + 1'b1; end
        default: ;
      endcase
      init_q <= init_now;
      rbus   <= (rbus | r_new) >> 1;
      wbus   <= (wbus | w_new) >> 1;
    end
  end

  // ---------------- assertions and covers ----------------
`ifdef SYNTHESIS
  `define MC_CHK(ID) \
    a_``ID: assert property (@(posedge clk) disable iff (!rst_n) !bad[R_``ID]); \
    c_``ID: cover  property (@(posedge clk) disable iff (!rst_n) tight[R_``ID]);
`else
  `define MC_CHK(ID) \
    a_``ID: assert property (@(posedge clk) disable iff (!rst_n) !bad[R_``ID]) else fail(R_``ID); \
    c_``ID: cover  property (@(posedge clk) disable iff (!rst_n) tight[R_``ID]);
`endif
  `MC_CHK(T01) `MC_CHK(T02) `MC_CHK(T03) `MC_CHK(T04) `MC_CHK(T05) `MC_CHK(T06) `MC_CHK(T07) `MC_CHK(T08)
  `MC_CHK(T09) `MC_CHK(T10) `MC_CHK(T11) `MC_CHK(T12) `MC_CHK(T13) `MC_CHK(T14) `MC_CHK(T15) `MC_CHK(T16)
  `MC_CHK(T17) `MC_CHK(T18) `MC_CHK(T19) `MC_CHK(T20) `MC_CHK(T21) `MC_CHK(T22) `MC_CHK(T23) `MC_CHK(T24)
  `MC_CHK(T25) `MC_CHK(T26) `MC_CHK(T27) `MC_CHK(T28) `MC_CHK(T29) `MC_CHK(T30) `MC_CHK(T31) `MC_CHK(T32)
  `MC_CHK(T33)
  `MC_CHK(D01) `MC_CHK(D02) `MC_CHK(D03)
  `MC_CHK(S01) `MC_CHK(S02) `MC_CHK(S03) `MC_CHK(S04) `MC_CHK(S05) `MC_CHK(S06)
  `MC_CHK(C03) `MC_CHK(C04)
  `undef MC_CHK

  // the data-bus lookahead must hold the latest burst (a profile or register value outside this is a bench error)
  a_CFG: assert property (@(posedge clk) disable iff (!rst_n)
                          int'(tim.cl) + BURST_CLK < LOOK && int'(tim.cwl) + BURST_CLK < LOOK
                          && tim.cl != '0 && tim.cwl != '0);

`ifndef SYNTHESIS
  // ---------------- simulation statistics (read by benches and scripts/sva_report.py) ----------------
  int    n_trig [NR], n_fail [NR], n_tight [NR], min_sl [NR];
  int    n_fail_total;
  string rname [NR];

  function automatic void clear_counts();
    for (int r = 0; r < NR; r++) begin n_trig[r] = 0; n_fail[r] = 0; n_tight[r] = 0; min_sl[r] = BIG; end
    n_fail_total = 0;
  endfunction

  function automatic void fail(input int r);
    n_fail[r]++;
    n_fail_total++;
    if (n_fail[r] <= MAX_PRINT)
      $display("SVA FAIL [%s] @%0t cmd %s bank %0d slack %0d", rname[r], $time, cmd.name(), b,
               (r < N_TIM) ? sl[r] : 0);
  endfunction

  // fired(id): failures counted for a rule ID string, for the self-test's set comparison
  function automatic int fired(input string id);
    for (int r = 0; r < NR; r++) if (rname[r] == id) return n_fail[r];
    return 0;
  endfunction

  initial begin
    rname = '{"T01","T02","T03","T04","T05","T06","T07","T08","T09","T10","T11","T12","T13","T14","T15",
              "T16","T17","T18","T19","T20","T21","T22","T23","T24","T25","T26","T27","T28","T29","T30",
              "T31","T32","T33","D01","D02","D03","S01","S02","S03","S04","S05","S06","C03","C04"};
    clear_counts();
  end

  always @(posedge clk)
    if (rst_n)
      for (int r = 0; r < NR; r++) begin
        if (tight[r]) n_tight[r]++;                     // independent of trig: S05's cover is init completing
        if (trig[r]) begin
          n_trig[r]++;
          if (r < N_TIM && sl[r] != BIG && sl[r] < min_sl[r]) min_sl[r] = sl[r];
        end
      end

  // One line per rule: triggers, failures, cover hits, smallest slack seen (timing rules; "-" if none).
  final begin
    for (int r = 0; r < NR; r++)
      $display("SVA_STAT %s trig %0d fail %0d cover %0d minslack %s", rname[r], n_trig[r], n_fail[r],
               n_tight[r], (r < N_TIM && min_sl[r] != BIG) ? $sformatf("%0d", min_sl[r]) : "-");
    $display("SVA_SUMMARY: %0d assertion failure(s)", n_fail_total);
  end
`endif
endmodule
