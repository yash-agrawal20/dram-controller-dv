// dram_model: behavioural DRAM device model and timing/protocol checker (Stage 3).
//
// Port-compatible with tb/stage2/dram_stub.sv, so it drops in behind mc_core. On every command it checks the
// rules of docs/timing_rules.md and reports each violation with its rule ID, both commands, both cycles and
// the gap. Violations are counted per rule in `viol`, which benches read hierarchically.
//
// Rule partition (each command pair is checked against exactly one rule of a family):
//   - "different bank" rules (T10, T14, T32) never apply to the same bank;
//   - with bank groups, a pair in the same bank group is checked against the _L rule (T10-T13) and a pair in
//     different groups against the _S rule (T14, T16-T18). gen_cfg.py checks L >= S, so checking only the L rule
//     inside a group loses nothing. Without bank groups (LPDDR4) the _L rules are not checked at all;
//   - T34 (REF -> REFpb) is T29 (REF -> any command), so it is reported as T29.
// Two rules can still fire together, by the profile's numbers, not by the model: see docs/dram_model.md.
//
// Cycle convention (same as the stub): the model samples the command bus on each rising edge; `cyc` counts
// edges. Read data for a RD sampled at cycle t is driven so that the controller samples beat 0 at t + CL
// (rule D01). Write data for a WR at t must be sampled at t + CWL .. t + CWL + burst - 1 (rule D02).
// Storage is sparse: one entry per burst, keyed {row, bank, column}. Unwritten bytes read as 0xFF.
module dram_model
  import mc_cfg_pkg::*;
  import mc_pkg::*;
#(
  parameter int MAX_PRINT = 5   // violation messages printed per rule; all are counted
)(
  input  logic                 clk,
  input  logic                 rst_n,
  input  timing_t              tim,
  input  cmd_e                 cmd,
  input  logic [BG_W-1:0]      bg,
  input  logic [BANK_BITS-1:0] bank,
  input  logic [ROW_BITS-1:0]  row,
  input  logic [COL_BITS-1:0]  col,
  input  logic                 wvalid,
  input  logic [DATA_W-1:0]    wdata,
  input  logic [DATA_W/8-1:0]  wmask,
  output logic                 rvalid,
  output logic [DATA_W-1:0]    rdata
);
  localparam longint NEVER = -64'sd1_000_000_000;   // "no such command yet": every gap from it is legal
  typedef logic [ROW_BITS+RIDX_W+COL_BITS-1:0] key_t;

  // ---------------- state ----------------
  logic [BURST_W-1:0]  mem [key_t];
  bit                  open_q  [N_BANKS];
  logic [ROW_BITS-1:0] row_q   [N_BANKS];
  longint t_act [N_BANKS], t_rd [N_BANKS], t_wr [N_BANKS], t_rda [N_BANKS], t_wra [N_BANKS];
  longint t_pre [N_BANKS], t_refpb [N_BANKS];
  longint t_prea, t_ref, t_mrs, t_reset;
  longint faw_q [$];                                  // cycles of the last 4 ACTs (T15)
  int     n_mrs;
  bit     init_ok;

  typedef struct { longint s; longint e; bit is_wr; longint at; } burst_t;   // data-bus occupancy [s, e)
  burst_t bus_q [$];
  typedef struct { longint due; key_t key; } xfer_t;
  xfer_t  rd_q [$];                                   // reads waiting for their data slot
  xfer_t  wr_q [$];                                   // writes waiting for their data beats
  int     rbeat, wbeat;
  logic [BURST_W-1:0] wbuf;

  // ---------------- results (read by benches) ----------------
  longint cyc;
  int     viol [string];                              // violations per rule ID
  int     n_viol;
  int     n_cmd [16];

  function automatic void clear_counts();
    viol.delete();
    n_viol = 0;
    foreach (n_cmd[i]) n_cmd[i] = 0;
  endfunction

  function automatic int count(input string rule);
    return viol.exists(rule) ? viol[rule] : 0;
  endfunction

  // ---------------- helpers ----------------
  function automatic int bidx_of(input logic [BG_W-1:0] g, input logic [BANK_BITS-1:0] b);
    return (HAS_BG != 0) ? int'(g) * N_BANK_PER_BG + int'(b) : int'(b);
  endfunction

  function automatic int bg_idx(input int b);
    return (HAS_BG != 0) ? b / N_BANK_PER_BG : 0;
  endfunction

  function automatic string cname(input cmd_e c);
    return c.name().substr(4, c.name().len() - 1);    // drop "CMD_"
  endfunction

  function automatic void report(input string rule, input string msg);
    if (!viol.exists(rule)) viol[rule] = 0;
    viol[rule]++;
    n_viol++;
    if (viol[rule] <= MAX_PRINT) $display("DRAM_MODEL VIOLATION [%s] @%0d %s", rule, cyc, msg);
  endfunction

  // Timing check: `prev` (cycle of command `pname` to bank `pb`, -1 = rank) must be at least `need` cycles
  // before the current command `c` to bank `b`.
  function automatic void gap(input string rule, input longint prev, input int need, input string pname,
                              input int pb, input cmd_e c, input int b, input string pname_need);
    if (prev != NEVER && cyc - prev < longint'(need))
      report(rule, $sformatf("%s%s @%0d -> %s%s @%0d: gap %0d < %s = %0d",
             pname, (pb < 0) ? "" : $sformatf(" b%0d", pb), prev,
             cname(c), (b < 0) ? "" : $sformatf(" b%0d", b), cyc, cyc - prev, pname_need, need));
  endfunction

  function automatic void reset_state();
    for (int i = 0; i < N_BANKS; i++) begin
      open_q[i] = 1'b0; row_q[i] = '0;
      t_act[i] = NEVER; t_rd[i] = NEVER; t_wr[i] = NEVER; t_rda[i] = NEVER; t_wra[i] = NEVER;
      t_pre[i] = NEVER; t_refpb[i] = NEVER;
    end
    t_prea = NEVER; t_ref = NEVER; t_mrs = NEVER;
    faw_q.delete(); bus_q.delete(); rd_q.delete(); wr_q.delete();
    n_mrs = 0; init_ok = 1'b0; rbeat = 0; wbeat = 0;
  endfunction

  // D03: a new burst on the data bus must not overlap a burst already scheduled.
  function automatic void bus_book(input bit is_wr, input int lat);
    burst_t nb;
    nb.s = cyc + longint'(lat); nb.e = nb.s + longint'(BURST_CLK); nb.is_wr = is_wr; nb.at = cyc;
    begin
      burst_t keep [$];
      foreach (bus_q[i]) if (bus_q[i].e > cyc) keep.push_back(bus_q[i]);
      bus_q = keep;
    end
    foreach (bus_q[i])
      if (nb.s < bus_q[i].e && bus_q[i].s < nb.e)
        report("D03", $sformatf("%s data [%0d,%0d) of cmd @%0d overlaps %s data [%0d,%0d) of cmd @%0d",
               is_wr ? "write" : "read", nb.s, nb.e, cyc,
               bus_q[i].is_wr ? "write" : "read", bus_q[i].s, bus_q[i].e, bus_q[i].at));
    bus_q.push_back(nb);
  endfunction

  // ---------------- per-command checks ----------------
  function automatic void check_cmd(input cmd_e c, input int b, input logic [BG_W-1:0] g_raw,
                                    input logic [BANK_BITS-1:0] bk_raw, input logic [ROW_BITS-1:0] r);
    int wrec, g;
    wrec = int'(tim.cwl) + BURST_CLK + int'(tim.twr);   // write recovery: WR -> PRE
    g    = bg_idx(b);

    // S05: nothing but MRS before init completes; MRS spacing; first MRS after the reset wait.
    if (!init_ok) begin
      if (c == CMD_MRS) begin
        if (n_mrs == 0 && cyc - t_reset < longint'(INIT_T_RESET_WAIT))
          report("S05", $sformatf("first MRS @%0d only %0d cycles after reset (< %0d)", cyc, cyc - t_reset,
                 INIT_T_RESET_WAIT));
        if (n_mrs != 0 && cyc - t_mrs < longint'(INIT_T_MRD))
          report("S05", $sformatf("MRS @%0d only %0d cycles after MRS @%0d (< tMRD %0d)", cyc, cyc - t_mrs,
                 t_mrs, INIT_T_MRD));
      end else
        report("S05", $sformatf("%s @%0d before init completes (%0d of %0d MRS seen)", cname(c), cyc, n_mrs,
               INIT_N_MRS));
    end

    // S06: address fields in range (only fields the command uses).
    if (c inside {CMD_ACT, CMD_RD, CMD_RDA, CMD_WR, CMD_WRA, CMD_PRE, CMD_REFPB}) begin
      if (HAS_BG == 0 && g_raw != '0)
        report("S06", $sformatf("%s @%0d: bank group %0d on a profile without bank groups", cname(c), cyc, g_raw));
      if (int'(bk_raw) >= N_BANK_PER_BG)
        report("S06", $sformatf("%s @%0d: bank %0d out of range", cname(c), cyc, bk_raw));
    end

    // T29 (and T34): nothing within tRFC of a REF.
    gap("T29", t_ref, int'(tim.trfc), "REF", -1, c, b, "tRFC");

    case (c)
      CMD_ACT: begin
        if (open_q[b]) report("S01", $sformatf("ACT b%0d @%0d: bank already open (row %0d)", b, cyc, row_q[b]));
        gap("T01", t_act[b], int'(tim.trc), "ACT", b, c, b, "tRC");
        gap("T05", t_pre[b], int'(tim.trp), "PRE", b, c, b, "tRP");
        gap("T08", t_rda[b], int'(tim.trtp) + int'(tim.trp), "RDA", b, c, b, "tRTP+tRP");
        gap("T09", t_wra[b], wrec + int'(tim.trp), "WRA", b, c, b, "CWL+burst+tWR+tRP");
        gap("T23", t_prea, int'(tim.trpab), "PREA", -1, c, b, "tRPab");
        if (REFPB_EN != 0) gap("T30", t_refpb[b], int'(tim.trfcpb), "REFPB", b, c, b, "tRFCpb");
        for (int o = 0; o < N_BANKS; o++) if (o != b) begin
          if (HAS_BG != 0 && bg_idx(o) == g) gap("T10", t_act[o], int'(tim.trrd_l), "ACT", o, c, b, "tRRD_L");
          else                               gap("T14", t_act[o], int'(tim.trrd_s), "ACT", o, c, b, "tRRD_S");
          if (REFPB_EN != 0) gap("T32", t_refpb[o], int'(tim.trrd_s), "REFPB", o, c, b, "tRRD_S");
        end
        if (faw_q.size() == 4 && cyc - faw_q[0] < longint'(tim.tfaw))
          report("T15", $sformatf("ACT b%0d @%0d is the 5th ACT since @%0d: window %0d < tFAW = %0d",
                 b, cyc, faw_q[0], cyc - faw_q[0], tim.tfaw));
      end

      CMD_RD, CMD_RDA: begin
        if (!open_q[b]) report("S02", $sformatf("%s b%0d @%0d: bank closed", cname(c), b, cyc));
        gap("T02", t_act[b], int'(tim.trcd_rd), "ACT", b, c, b, "tRCD_RD");
        for (int o = 0; o < N_BANKS; o++) begin
          if (HAS_BG != 0 && bg_idx(o) == g) begin
            gap("T11", t_rd[o], int'(tim.tccd_l), "RD", o, c, b, "tCCD_L");
            gap("T13", t_wr[o], int'(tim.cwl) + BURST_CLK + int'(tim.twtr_l), "WR", o, c, b, "CWL+burst+tWTR_L");
          end else begin
            gap("T16", t_rd[o], int'(tim.tccd_s), "RD", o, c, b, "tCCD_S");
            gap("T18", t_wr[o], int'(tim.cwl) + BURST_CLK + int'(tim.twtr_s), "WR", o, c, b, "CWL+burst+tWTR_S");
          end
        end
        bus_book(1'b0, int'(tim.cl));
      end

      CMD_WR, CMD_WRA: begin
        if (!open_q[b]) report("S02", $sformatf("%s b%0d @%0d: bank closed", cname(c), b, cyc));
        gap("T03", t_act[b], int'(tim.trcd_wr), "ACT", b, c, b, "tRCD_WR");
        for (int o = 0; o < N_BANKS; o++) begin
          if (HAS_BG != 0 && bg_idx(o) == g) gap("T12", t_wr[o], int'(tim.tccd_l), "WR", o, c, b, "tCCD_L");
          else                               gap("T17", t_wr[o], int'(tim.tccd_s), "WR", o, c, b, "tCCD_S");
          gap("T19", t_rd[o], int'(tim.trtw), "RD", o, c, b, "tRTW");
        end
        bus_book(1'b1, int'(tim.cwl));
      end

      CMD_PRE: begin
        if (!open_q[b]) report("C03", $sformatf("PRE b%0d @%0d: bank already closed", b, cyc));
        gap("T04", t_act[b], int'(tim.tras), "ACT", b, c, b, "tRAS");
        gap("T06", t_rd[b], int'(tim.trtp), "RD", b, c, b, "tRTP");
        gap("T07", t_wr[b], wrec, "WR", b, c, b, "CWL+burst+tWR");
      end

      CMD_PREA: begin
        for (int o = 0; o < N_BANKS; o++) begin
          gap("T20", t_act[o], int'(tim.tras), "ACT", o, c, -1, "tRAS");
          gap("T21", t_rd[o], int'(tim.trtp), "RD", o, c, -1, "tRTP");
          gap("T22", t_wr[o], wrec, "WR", o, c, -1, "CWL+burst+tWR");
        end
      end

      CMD_REF: begin
        for (int o = 0; o < N_BANKS; o++) begin
          if (open_q[o]) report("S03", $sformatf("REF @%0d: bank %0d open", cyc, o));
          gap("T24", t_act[o], int'(tim.trc), "ACT", o, c, -1, "tRC");
          gap("T25", t_pre[o], int'(tim.trp), "PRE", o, c, -1, "tRP");
          gap("T27", t_rda[o], int'(tim.trtp) + int'(tim.trp), "RDA", o, c, -1, "tRTP+tRP");
          gap("T28", t_wra[o], wrec + int'(tim.trp), "WRA", o, c, -1, "CWL+burst+tWR+tRP");
          if (REFPB_EN != 0) gap("T33", t_refpb[o], int'(tim.trfcpb), "REFPB", o, c, -1, "tRFCpb");
        end
        gap("T26", t_prea, int'(tim.trpab), "PREA", -1, c, -1, "tRPab");
      end

      CMD_REFPB: begin
        if (REFPB_EN == 0) report("S04", $sformatf("REFPB b%0d @%0d: profile has no per-bank refresh", b, cyc));
        else begin
          if (open_q[b]) report("S04", $sformatf("REFPB b%0d @%0d: bank open", b, cyc));
          gap("T30", t_refpb[b], int'(tim.trfcpb), "REFPB", b, c, b, "tRFCpb");
          gap("T31", t_pre[b], int'(tim.trp), "PRE", b, c, b, "tRP");
          for (int o = 0; o < N_BANKS; o++) if (o != b)
            gap("T32", t_act[o], int'(tim.trrd_s), "ACT", o, c, b, "tRRD_S");
        end
      end

      default: ;   // MRS: only S05 applies
    endcase
  endfunction

  // ---------------- state update after the checks ----------------
  function automatic void apply_cmd(input cmd_e c, input int b, input logic [ROW_BITS-1:0] r,
                                    input logic [COL_BITS-1:0] cl);
    key_t k;
    k = {row_q[b], RIDX_W'(b), cl};
    case (c)
      CMD_ACT: begin
        open_q[b] = 1'b1; row_q[b] = r; t_act[b] = cyc;
        faw_q.push_back(cyc);
        if (faw_q.size() > 4) void'(faw_q.pop_front());
      end
      CMD_RD, CMD_RDA: begin
        t_rd[b] = cyc;
        rd_q.push_back('{due: cyc + longint'(tim.cl), key: k});
        if (c == CMD_RDA) begin t_rda[b] = cyc; open_q[b] = 1'b0; end
      end
      CMD_WR, CMD_WRA: begin
        t_wr[b] = cyc;
        wr_q.push_back('{due: cyc + longint'(tim.cwl), key: k});
        if (c == CMD_WRA) begin t_wra[b] = cyc; open_q[b] = 1'b0; end
      end
      CMD_PRE:   begin open_q[b] = 1'b0; t_pre[b] = cyc; end
      CMD_PREA:  begin for (int i = 0; i < N_BANKS; i++) open_q[i] = 1'b0; t_prea = cyc; end
      CMD_REF:   t_ref = cyc;
      CMD_REFPB: t_refpb[b] = cyc;
      CMD_MRS:   begin t_mrs = cyc; n_mrs++; end
      default: ;
    endcase
  endfunction

  // ---------------- main ----------------
  initial begin
    cyc = 0; t_reset = 0;
    clear_counts();
    reset_state();
    rvalid = 1'b0; rdata = '0;
  end

  always @(posedge clk) begin
    int b;
    bit in_win;
    cyc++;
    if (!rst_n) begin
      reset_state();
      t_reset = cyc + 1;            // first cycle with reset released, at the earliest
      rvalid <= 1'b0;
      rdata  <= '0;
    end else begin
      // init completes tZQinit after the last init MRS (S05)
      if (!init_ok && n_mrs >= INIT_N_MRS && cyc - t_mrs >= longint'(INIT_T_ZQINIT)) init_ok = 1'b1;

      if (cmd != CMD_NOP) begin
        b = bidx_of(bg, bank);
        if (b >= N_BANKS) b = N_BANKS - 1;     // out-of-range fields are reported by S06; keep indexing safe
        n_cmd[int'(cmd)]++;
        check_cmd(cmd, b, bg, bank, row);
        apply_cmd(cmd, b, row, col);
      end

      // ---- write data (D02): beats exactly at [due, due + burst) of the oldest pending WR ----
      in_win = (wr_q.size() != 0 && cyc >= wr_q[0].due);
      if (in_win && cyc == wr_q[0].due + longint'(wbeat)) begin
        if (!wvalid)
          report("D02", $sformatf("write data beat %0d missing @%0d (WR @%0d, CWL %0d)", wbeat, cyc,
                 wr_q[0].due - longint'(tim.cwl), tim.cwl));
        for (int k = 0; k < DATA_W / 8; k++)
          if (wvalid && wmask[k]) wbuf[wbeat * DATA_W + k * 8 +: 8] = wdata[k * 8 +: 8];
          else wbuf[wbeat * DATA_W + k * 8 +: 8] = mem.exists(wr_q[0].key)
                                                 ? mem[wr_q[0].key][wbeat * DATA_W + k * 8 +: 8] : 8'hFF;
        wbeat++;
        if (wbeat == BURST_CLK) begin
          mem[wr_q[0].key] = wbuf;
          void'(wr_q.pop_front());
          wbeat = 0;
        end
      end else if (wvalid)
        report("D02", $sformatf("write data @%0d outside any write burst window", cyc));

      // ---- read data (D01): driven so the controller samples beat 0 at RD + CL ----
      if (rd_q.size() != 0 && cyc >= rd_q[0].due - 1) begin
        logic [BURST_W-1:0] d;
        d = mem.exists(rd_q[0].key) ? mem[rd_q[0].key] : {BURST_W{1'b1}};
        rvalid <= 1'b1;
        rdata  <= d[rbeat * DATA_W +: DATA_W];
        rbeat++;
        if (rbeat == BURST_CLK) begin
          rbeat = 0;
          void'(rd_q.pop_front());
        end
      end else begin
        rvalid <= 1'b0;
        rdata  <= '0;
      end
    end
  end

  final begin
    $display("DRAM_MODEL SUMMARY: %0d violation(s), %0d ACT %0d RD %0d RDA %0d WR %0d WRA %0d PRE %0d PREA %0d REF %0d REFPB",
             n_viol, n_cmd[CMD_ACT], n_cmd[CMD_RD], n_cmd[CMD_RDA], n_cmd[CMD_WR], n_cmd[CMD_WRA],
             n_cmd[CMD_PRE], n_cmd[CMD_PREA], n_cmd[CMD_REF], n_cmd[CMD_REFPB]);
    foreach (viol[r]) $display("DRAM_MODEL SUMMARY: [%s] %0d", r, viol[r]);
  end
endmodule
