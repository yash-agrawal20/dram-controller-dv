// tb_model_selftest: directed self-test of dram_model (Stage 3), driving the command bus directly.
//
// For every rule of docs/timing_rules.md that applies to the profile:
//   legal   - a sequence with the rule's critical gap exactly at its minimum: the model must report nothing;
//   illegal - the same sequence one cycle short (or the state-rule variant): the model must report exactly the
//             expected set of rules, which is the rule itself plus any companion the profile's numbers force
//             (listed in docs/dram_model.md; each companion is computed here, not hard-coded per profile).
// Plus a data test: written bursts read back with masks, beat 0 exactly CL after the RD (D01).
//
// Stage 5: the SVA checker (tb/sva/dram_timing_checker.sv) watches the same bus. Every case is judged twice,
// against the model and against the checker, which must fire exactly the same rules, except:
//   - two write bursts overlapping on the bus (T12 / T17 illegal cases): the model also reports D02 (it expects
//     one burst's beats after the other); the checker sees the union of the two windows driven and reports
//     only the overlap (D03);
//   - two read bursts overlapping (T11 / T16 illegal cases): the model cannot return both at once, so it
//     plays the second burst after the first, one or more cycles late; the checker sees rvalid outside every
//     read window and also reports D01. Both are the documented companions of an overlap (D03);
//   - C04 (an encoding outside cmd_e): only the checker has the rule; the model ignores the value.
//
// Driving convention: the bench drives the bus on falling edges; the model samples on the next rising edge.
// Step k of the bench is one cycle, so a gap of N steps between two commands is a gap of N cycles to the model.
module tb_model_selftest;
  import mc_cfg_pkg::*;
  import mc_pkg::*;

  logic clk = 1'b0, rst_n = 1'b0;
  always #5 clk = ~clk;

  timing_t              tim = TIMING_DEF;
  cmd_e                 cmd = CMD_NOP;
  logic [BG_W-1:0]      bg = '0;
  logic [BANK_BITS-1:0] bank = '0;
  logic [ROW_BITS-1:0]  row = '0;
  logic [COL_BITS-1:0]  col = '0;
  logic                 wvalid = 1'b0;
  logic [DATA_W-1:0]    wdata = '0;
  logic [DATA_W/8-1:0]  wmask = '0;
  logic                 rvalid;
  logic [DATA_W-1:0]    rdata;

  dram_model #(.MAX_PRINT(3)) u_model (.*);
  dram_timing_checker #(.MAX_PRINT(2)) u_chk (.clk, .rst_n, .tim, .cmd, .bg, .bank, .wvalid, .rvalid);

  // ---------------- profile numbers ----------------
  localparam int B = BURST_CLK;
  int CL, CWL, RCD_RD, RCD_WR, RP, RPAB, RAS, RC, RRD_S, RRD_L, FAW, CCD_S, CCD_L, WTR_S, WTR_L, RTW, RTP,
      WREC, RFC, RFCPB;
  int B_SAMEBG, B_DIFFBG;   // a second bank in bank 0's group (if any), and one in another group

  // ---------------- driver ----------------
  longint step;
  typedef struct { logic [DATA_W-1:0] d; logic [DATA_W/8-1:0] m; } beat_t;
  beat_t  wsched [longint];          // step -> write beat to drive
  typedef struct { longint st; logic [DATA_W-1:0] d; } rbeat_t;
  rbeat_t rmon [$];                  // read beats seen
  int     wshift = 0;                // data-timing error injection for D02
  logic [BG_W-1:0] bg_force = '0;    // S06 injection
  bit     use_bg_force = 1'b0;

  bit force_cmd = 1'b0;               // C04 injection: drive encoding 11 for one step
  task automatic tick();
    @(negedge clk);
    if (rvalid) rmon.push_back('{st: step, d: rdata});
    cmd = force_cmd ? cmd_e'(4'd11) : CMD_NOP;
    if (wsched.exists(step)) begin
      wvalid = 1'b1; wdata = wsched[step].d; wmask = wsched[step].m;
      wsched.delete(step);
    end else begin
      wvalid = 1'b0; wdata = '0; wmask = '0;
    end
    step++;
  endtask

  task automatic nop(input int n);
    for (int i = 0; i < n; i++) tick();
  endtask

  // One command, driven for one step. Returns the step it was driven on.
  function automatic void sched_wr(input longint s, input logic [BURST_W-1:0] d, input logic [BURST_BYTES-1:0] m);
    for (int k = 0; k < B; k++)
      wsched[s + CWL + wshift + k] = '{d: d[k * DATA_W +: DATA_W], m: m[k * (DATA_W / 8) +: DATA_W / 8]};
  endfunction

  task automatic issue(input cmd_e c, input int b, input int r = 0, input int cl = 0,
                       input logic [BURST_W-1:0] d = '0, input logic [BURST_BYTES-1:0] m = '1);
    longint s;
    s = step;
    if (c inside {CMD_WR, CMD_WRA}) sched_wr(s, (d == '0) ? {BURST_W / 32{32'hA5A5_0000 + 32'(s)}} : d, m);
    tick();                                   // tick() clears cmd at the start of the step: set it after
    // the bus values for step s were cleared at the falling edge above; overwrite them now (same delta)
    cmd  = c;
    bg   = use_bg_force ? bg_force : bg_of(RIDX_W'(b));
    bank = BANK_BITS'(bank_in_bg(RIDX_W'(b)));
    row  = ROW_BITS'(r);
    col  = COL_BITS'(cl);
  endtask

  // `at(g, ...)`: issue a command g cycles after the previous one.
  task automatic at(input int g, input cmd_e c, input int b, input int r = 0, input int cl = 0);
    if (g < 1) $fatal(1, "TB: gap %0d < 1", g);
    nop(g - 1);
    issue(c, b, r, cl);
  endtask

  // ---------------- case framework ----------------
  string all_rules [$] = '{"T01","T02","T03","T04","T05","T06","T07","T08","T09","T10","T11","T12","T13","T14",
                           "T15","T16","T17","T18","T19","T20","T21","T22","T23","T24","T25","T26","T27","T28",
                           "T29","T30","T31","T32","T33","D02","D03","S01","S02","S03","S04","S05","S06","C03",
                           "C04"};
  // rules only the checker has; the D01 data case is separate (data_test)
  string chk_only [$] = '{"C04", "D01"};
  int  n_pass, n_fail, n_pass_c, n_fail_c;
  bit  legal_ok [string], illegal_ok [string], na [string];

  task automatic reset_and_init(input bit do_init = 1'b1);
    @(negedge clk); rst_n = 1'b0; cmd = CMD_NOP; wvalid = 1'b0;
    wsched.delete(); rmon.delete(); wshift = 0; use_bg_force = 1'b0;
    nop(3);
    rst_n = 1'b1;
    if (do_init) begin
      nop(INIT_T_RESET_WAIT + 1);
      for (int i = 0; i < INIT_N_MRS; i++) begin
        issue(CMD_MRS, 0, i);
        nop(INIT_T_MRD - 1);
      end
      nop(INIT_T_ZQINIT + 1);
    end
    u_model.clear_counts();
    u_chk.clear_counts();
  endtask

  function automatic string join_ids(input string q [$]);
    string s;
    s = "";
    foreach (q[i]) s = {s, " ", q[i]};
    return s;
  endfunction

  function automatic bit same_set(input string a [$], input string b [$]);
    if (a.size() != b.size()) return 1'b0;
    foreach (a[i]) if (a[i] != b[i]) return 1'b0;
    return 1'b1;
  endfunction

  // Compare the rules that fired, in the model and in the SVA checker, with the expected sets; print the verdict.
  // `exp_chk` is the checker's expected set; empty "?" means "same as the model's" (the usual case).
  task automatic finish_case(input string rule, input bit illegal, input string exp [$],
                             input string exp_chk [$] = '{"?"});
    string got [$], got_c [$];
    bit ok_m, ok_c;
    nop(CL + CWL + 4 * B + 8);                        // let data windows close
    foreach (all_rules[i]) begin
      if (u_model.count(all_rules[i]) > 0) got.push_back(all_rules[i]);
      if (u_chk.fired(all_rules[i]) > 0)   got_c.push_back(all_rules[i]);
    end
    foreach (chk_only[i]) if (u_chk.fired(chk_only[i]) > 0 && !(chk_only[i] inside {all_rules}))
      got_c.push_back(chk_only[i]);
    if (exp_chk.size() == 1 && exp_chk[0] == "?") exp_chk = exp;
    exp.sort(); got.sort(); exp_chk.sort(); got_c.sort();
    ok_m = same_set(got, exp);
    ok_c = same_set(got_c, exp_chk);
    if (ok_m) n_pass++; else n_fail++;
    if (ok_c) n_pass_c++; else n_fail_c++;
    if (illegal) illegal_ok[rule] = ok_m && ok_c; else legal_ok[rule] = ok_m && ok_c;
    $display("SELFTEST %-4s %-7s %s  expected {%s } got {%s }   | SVA %s expected {%s } got {%s }",
             rule, illegal ? "illegal" : "legal", ok_m ? "PASS" : "FAIL", join_ids(exp), join_ids(got),
             ok_c ? "PASS" : "FAIL", join_ids(exp_chk), join_ids(got_c));
  endtask

  // ---------------- rule sequences ----------------
  // d = 0: critical gap at its minimum; d = -1: one cycle short. `exp` gets the companions the numbers force.
  task automatic run_rule(input string id, input bit ill);
    int    d, b0, bs, bx, g4, gsum;
    string exp [$], exp_c [$];
    bit    no_d02, add_d01;
    no_d02 = 1'b0; add_d01 = 1'b0;
    d  = ill ? -1 : 0;
    b0 = 0; bs = B_SAMEBG; bx = B_DIFFBG;
    if (ill) exp.push_back(id);
    reset_and_init(id != "S05");
    case (id)
      // ---- bank-scope timing ----
      "T01": begin issue(CMD_ACT, b0); at(RCD_RD, CMD_RDA, b0); at(RC - RCD_RD + d, CMD_ACT, b0); end
      "T02": begin issue(CMD_ACT, b0); at(RCD_RD + d, CMD_RD, b0); end
      "T03": begin issue(CMD_ACT, b0); at(RCD_WR + d, CMD_WR, b0); end
      "T04": begin issue(CMD_ACT, b0); at(RAS + d, CMD_PRE, b0); end
      "T05": begin issue(CMD_ACT, b0); at(RAS + 10, CMD_PRE, b0); at(RP + d, CMD_ACT, b0); end
      "T06": begin issue(CMD_ACT, b0); at(RAS, CMD_RD, b0); at(RTP + d, CMD_PRE, b0); end
      "T07": begin issue(CMD_ACT, b0); at(RAS, CMD_WR, b0); at(WREC + d, CMD_PRE, b0); end
      "T08": begin issue(CMD_ACT, b0); at(RC, CMD_RDA, b0); at(RTP + RP + d, CMD_ACT, b0); end
      "T09": begin issue(CMD_ACT, b0); at(RC, CMD_WRA, b0); at(WREC + RP + d, CMD_ACT, b0); end
      // ---- bank-group scope (profiles with bank groups) ----
      "T10": begin issue(CMD_ACT, b0); at(RRD_L + d, CMD_ACT, bs); end
      "T11": begin issue(CMD_ACT, b0); at(RRD_L, CMD_ACT, bs); at(RCD_RD, CMD_RD, b0); at(CCD_L + d, CMD_RD, bs);
                   if (ill && CCD_L - 1 < B) begin exp.push_back("D03"); add_d01 = 1'b1; end end
      "T12": begin issue(CMD_ACT, b0); at(RRD_L, CMD_ACT, bs); at(RCD_WR, CMD_WR, b0); at(CCD_L + d, CMD_WR, bs);
                   if (ill && CCD_L - 1 < B) begin exp.push_back("D03"); exp.push_back("D02"); no_d02 = 1'b1; end end
      "T13": begin issue(CMD_ACT, b0); at(RRD_L, CMD_ACT, bs); at(RCD_WR, CMD_WR, b0);
                   at(CWL + B + WTR_L + d, CMD_RD, bs); end
      // ---- rank scope ----
      "T14": begin issue(CMD_ACT, b0); at(RRD_S + d, CMD_ACT, bx); end
      "T15": begin
        // 5 ACTs to 5 banks, spread over the groups; ACT 5 is tFAW (+d) after ACT 1. Each gap is tRRD_S except the
        // last, which takes the rest. If the profile's tFAW <= 4 x tRRD_S, the last gap is forced below tRRD_S
        // (illegal case only) and T14 fires too: the documented companion.
        g4 = ill ? FAW - 1 - 3 * RRD_S : ((FAW - 3 * RRD_S > RRD_S) ? FAW - 3 * RRD_S : RRD_S);
        issue(CMD_ACT, faw_bank(0));
        for (int i = 1; i < 4; i++) at(RRD_S, CMD_ACT, faw_bank(i));
        at(g4, CMD_ACT, faw_bank(4));
        if (ill && g4 < RRD_S) exp.push_back("T14");
      end
      "T16": begin issue(CMD_ACT, b0); at(RRD_S, CMD_ACT, bx); at(RCD_RD, CMD_RD, b0); at(CCD_S + d, CMD_RD, bx);
                   if (ill && CCD_S - 1 < B) begin exp.push_back("D03"); add_d01 = 1'b1; end end
      "T17": begin issue(CMD_ACT, b0); at(RRD_S, CMD_ACT, bx); at(RCD_WR, CMD_WR, b0); at(CCD_S + d, CMD_WR, bx);
                   // two write bursts overlapping on the bus: one bus cannot carry both, so beats go missing (D02)
                   if (ill && CCD_S - 1 < B) begin exp.push_back("D03"); exp.push_back("D02"); no_d02 = 1'b1; end end
      "T18": begin issue(CMD_ACT, b0); at(RRD_S, CMD_ACT, bx); at(RCD_WR, CMD_WR, b0);
                   at(CWL + B + WTR_S + d, CMD_RD, bx); end
      "T19": begin issue(CMD_ACT, b0); at(RCD_RD, CMD_RD, b0); at(RTW + d, CMD_WR, b0);
                   if (ill && RTW - 1 < CL + B - CWL) exp.push_back("D03"); end
      "T20": begin issue(CMD_ACT, b0); at(RAS + d, CMD_PREA, 0); end
      "T21": begin issue(CMD_ACT, b0); at(RAS, CMD_RD, b0); at(RTP + d, CMD_PREA, 0); end
      "T22": begin issue(CMD_ACT, b0); at(RAS, CMD_WR, b0); at(WREC + d, CMD_PREA, 0); end
      "T23": begin issue(CMD_ACT, b0); at(RAS + 10, CMD_PREA, 0); at(RPAB + d, CMD_ACT, b0); end
      "T24": begin issue(CMD_ACT, b0); at(RCD_RD, CMD_RDA, b0); at(RC - RCD_RD + d, CMD_REF, 0); end
      "T25": begin issue(CMD_ACT, b0); at(RAS + 10, CMD_PRE, b0); at(RP + d, CMD_REF, 0); end
      "T26": begin issue(CMD_ACT, b0); at(RAS + 10, CMD_PREA, 0); at(RPAB + d, CMD_REF, 0); end
      "T27": begin issue(CMD_ACT, b0); at(RC, CMD_RDA, b0); at(RTP + RP + d, CMD_REF, 0); end
      "T28": begin issue(CMD_ACT, b0); at(RC, CMD_WRA, b0); at(WREC + RP + d, CMD_REF, 0); end
      "T29": begin issue(CMD_REF, 0); at(RFC + d, CMD_ACT, b0); end
      // ---- per-bank refresh (refpb profiles) ----
      "T30": begin issue(CMD_REFPB, b0); at(RFCPB + d, CMD_ACT, b0); end
      "T30r":begin issue(CMD_REFPB, b0); at(RFCPB + d, CMD_REFPB, b0); if (ill) exp[0] = "T30"; end
      "T31": begin issue(CMD_ACT, b0); at(RAS, CMD_PRE, b0); at(RP + d, CMD_REFPB, b0); end
      "T32": begin issue(CMD_ACT, b0); at(RRD_S + d, CMD_REFPB, bs); end
      "T32r":begin issue(CMD_REFPB, b0); at(RRD_S + d, CMD_ACT, bs); if (ill) exp[0] = "T32"; end
      "T33": begin issue(CMD_REFPB, b0); at(RFCPB + d, CMD_REF, 0); end
      "T34": begin issue(CMD_REF, 0); at(RFC + d, CMD_REFPB, b0); if (ill) exp[0] = "T29"; end
      // ---- data bus ----
      "D02": begin wshift = ill ? 1 : 0; issue(CMD_ACT, b0); at(RCD_WR, CMD_WR, b0); end
      "D03": begin
        // read data then write data on the bus at once: a RD and a WR closer than CL + burst - CWL. tRTW is at
        // least that (gen_cfg.py sanity rule), so T19 always fires with it.
        issue(CMD_ACT, b0); at(RCD_RD, CMD_RD, b0);
        at(ill ? CL + B - CWL - 1 : RTW, CMD_WR, b0);
        if (ill) exp.push_back("T19");
      end
      // ---- state rules ----
      "S01": begin issue(CMD_ACT, b0); if (!ill) at(RAS, CMD_PRE, b0); at(RC, CMD_ACT, b0); end  // illegal: no PRE
      "S02": begin if (!ill) issue(CMD_ACT, b0); at(RCD_RD, CMD_RD, ill ? bs : b0); end
      "S03": begin issue(CMD_ACT, b0); if (!ill) at(RAS, CMD_PRE, b0); at(RC, CMD_REF, 0); end
      "S04": begin issue(CMD_ACT, ill ? b0 : bs); if (!ill) at(RAS, CMD_PRE, bs);
                   at(RC, CMD_REFPB, b0); end                              // illegal: REFpb to the open bank
      "S05": begin
        if (ill) issue(CMD_ACT, b0);            // a command right after reset, before any MRS
        else begin                              // the full init sequence, then a command
          nop(INIT_T_RESET_WAIT + 1);
          for (int i = 0; i < INIT_N_MRS; i++) begin issue(CMD_MRS, 0, i); nop(INIT_T_MRD - 1); end
          nop(INIT_T_ZQINIT + 1); issue(CMD_ACT, b0);
        end
      end
      "S06": begin bg_force = ill ? BG_W'(1) : '0; use_bg_force = 1'b1; issue(CMD_ACT, b0); end
      "C03": begin issue(CMD_ACT, bs); at(RAS, CMD_PRE, ill ? b0 : bs); end
      // C04: an encoding outside cmd_e (11) instead of a NOP; the model has no such rule
      "C04": begin issue(CMD_ACT, b0); if (ill) begin nop(1); force_cmd = 1'b1; tick(); force_cmd = 1'b0; end
                   else nop(2);
                   if (ill) begin exp.delete(); exp_c.push_back("C04"); end end
      default: $fatal(1, "TB: no sequence for %s", id);
    endcase
    if (no_d02 || add_d01) begin
      foreach (exp[i]) if (!(no_d02 && exp[i] == "D02")) exp_c.push_back(exp[i]);
      if (add_d01) exp_c.push_back("D01");
      finish_case(id, ill, exp, exp_c);
    end else if (id == "C04") finish_case(id, ill, exp, exp_c);
    else finish_case(id, ill, exp);
  endtask

  // Bank for the i-th ACT of the tFAW sequence: round-robin over the groups, so tRRD_S is the binding gap.
  function automatic int faw_bank(input int i);
    return (HAS_BG != 0) ? (i % N_BG) * N_BANK_PER_BG + i / N_BG : i;
  endfunction

  // ---------------- data test (D01, storage, masks) ----------------
  task automatic data_test();
    logic [BURST_W-1:0] d1, d2, exp1, exp2;
    logic [BURST_BYTES-1:0] m2;
    longint s_rd1, s_rd2;
    bit ok;
    reset_and_init();
    for (int i = 0; i < BURST_W / 32; i++) begin d1[i * 32 +: 32] = $urandom; d2[i * 32 +: 32] = $urandom; end
    m2 = BURST_BYTES'(64'h5A5A_5A5A_5A5A_5A5A);
    issue(CMD_ACT, 1, 77);
    nop(RCD_WR - 1);
    issue(CMD_WR, 1, 77, 3, d1, '1);                           // full burst to col 3
    nop(CCD_L + 20);
    issue(CMD_WR, 1, 77, 5, d2, m2);                           // masked burst to unwritten col 5
    nop(WREC + 10);
    s_rd1 = step; issue(CMD_RD, 1, 77, 3);
    nop(CCD_L + 20);
    s_rd2 = step; issue(CMD_RD, 1, 77, 5);
    nop(CL + 4 * B);
    exp1 = d1;
    for (int k = 0; k < BURST_BYTES; k++) exp2[k * 8 +: 8] = m2[k] ? d2[k * 8 +: 8] : 8'hFF;
    ok = (rmon.size() == 2 * B) && (u_model.n_viol == 0) && (u_chk.n_fail_total == 0);
    if (ok) begin
      ok = (rmon[0].st == s_rd1 + CL) && (rmon[B].st == s_rd2 + CL);   // D01: beat 0 exactly CL after the RD
      for (int k = 0; k < B; k++) begin
        if (rmon[k].d     != exp1[k * DATA_W +: DATA_W]) ok = 1'b0;
        if (rmon[B + k].d != exp2[k * DATA_W +: DATA_W]) ok = 1'b0;
        if (k > 0 && (rmon[k].st != rmon[k - 1].st + 1)) ok = 1'b0;    // beats back to back
      end
    end
    if (ok) n_pass++; else n_fail++;
    $display("SELFTEST D01  data    %s  (%0d beats, first at RD+%0d, %0d violations)", ok ? "PASS" : "FAIL",
             rmon.size(), (rmon.size() != 0) ? rmon[0].st - s_rd1 : -1, u_model.n_viol);
  endtask

  // ---------------- main ----------------
  function automatic bit applies(input string id);
    if (id inside {"T10", "T11", "T12", "T13"}) return HAS_BG != 0;      // no bank groups: _L rules not checked
    if (id inside {"T30", "T30r", "T31", "T32", "T32r", "T33", "T34"}) return REFPB_EN != 0;
    if (id == "S06") return HAS_BG == 0;                                // with groups every field value is legal
    if (id == "S04") return REFPB_EN != 0;                              // else: case S04nb below
    return 1'b1;
  endfunction

  initial begin
    string cases [$];
    int    n_rules;
    CL = tim.cl; CWL = tim.cwl; RCD_RD = tim.trcd_rd; RCD_WR = tim.trcd_wr; RP = tim.trp; RPAB = tim.trpab;
    RAS = tim.tras; RC = tim.trc; RRD_S = tim.trrd_s; RRD_L = tim.trrd_l; FAW = tim.tfaw; CCD_S = tim.tccd_s;
    CCD_L = tim.tccd_l; WTR_S = tim.twtr_s; WTR_L = tim.twtr_l; RTW = tim.trtw; RTP = tim.trtp;
    WREC = CWL + B + int'(tim.twr); RFC = tim.trfc; RFCPB = tim.trfcpb;
    B_SAMEBG = 1;
    B_DIFFBG = (HAS_BG != 0) ? N_BANK_PER_BG : 1;
    step = 0; n_pass = 0; n_fail = 0; n_pass_c = 0; n_fail_c = 0;
    $display("SELFTEST profile %0d: %0d banks, %0d groups, burst %0d", PROFILE_ID, N_BANKS, N_BG, B);

    cases = all_rules;
    cases.push_back("T30r"); cases.push_back("T32r"); cases.push_back("T34");
    foreach (cases[i]) begin
      if (!applies(cases[i])) begin
        na[cases[i]] = 1'b1;
        $display("SELFTEST %-4s n/a     (does not apply to this profile)", cases[i]);
        continue;
      end
      run_rule(cases[i], 1'b0);
      run_rule(cases[i], 1'b1);
    end
    // S04 on a profile without per-bank refresh: every REFpb is illegal, so there is only an illegal case.
    if (REFPB_EN == 0) begin
      string e [$];
      e.push_back("S04");
      reset_and_init(); issue(CMD_REFPB, 0); finish_case("S04", 1'b1, e);
      na.delete("S04");
    end
    data_test();

    n_rules = 0;
    foreach (cases[i]) if (!na.exists(cases[i])) n_rules++;
    $display("SELFTEST_SVA: %0d cases agree with the expected checker set, %0d do not", n_pass_c, n_fail_c);
    $display("SELFTEST_RESULT: %s  (%0d checks passed, %0d failed; %0d rule cases, %0d n/a; SVA %0d/%0d)",
             (n_fail == 0 && n_fail_c == 0) ? "PASS" : "FAIL", n_pass, n_fail, n_rules, na.size(),
             n_pass_c, n_pass_c + n_fail_c);
    $finish;
  end
endmodule
