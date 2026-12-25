// mc_reg_sb.svh: APB register checker (new; the bridge checked its registers through its AXI scoreboard).
//
// Keeps its own copy of every writable register, written from docs/regmap.md (not from the register model,
// so the RAL mirror and this checker are two separate predictions), and checks every APB transfer:
//   REG-ERR     PSLVERR exactly when docs/regmap.md (D22) says: unmapped or unaligned address, write to
//               a read-only register, write to CTRL or a timing register while not idle, an unusable
//               value (CTRL.page_policy = 3; WBUF_WM with HI = 0, HI > 16 or LO >= HI)
//   REG-DATA    read data: ID from the profile, writable registers from this copy (reserved bits 0),
//               CNT_CTRL and unmapped addresses read 0
//   REG-STATUS  STATUS equals the controller state on the probe in the same cycle, error bits 0
//   REG-IDLE    `idle` is never 1 while an AXI transaction is between its address handshake and its
//               response (D23), the part of the idle definition the testbench sees directly
// Whether the controller was idle comes from its `idle` output at the completing edge, which REG-IDLE
// cross-checks against the AXI traffic.

typedef class mc_coverage;

class mc_reg_sb extends uvm_subscriber #(mc_apb_item);
  `uvm_component_utils(mc_reg_sb)
  probe_vif_t    pvif;
  mc_axi_monitor axi_mon;
  mc_coverage    cov;                    // sampled from here, after the outcome is known
  logic [31:0]   ctrl, cap, adapt, wm;
  logic [31:0]   tval [mc_ral_pkg::N_TIMING];
  int unsigned   n_xfer, n_err_exp, n_busy_refused, n_errors;
  bit            cnt_cleared;              // a CNT_CTRL clear completed (the test resyncs its tallies)

  // coverage hooks: (register index, outcome) of the last transfer, read by mc_coverage
  int  last_reg;     // -1 unmapped / unaligned
  int  last_outcome; // 0 read, 1 write accepted, 2 refused busy, 3 refused value, 4 refused read-only, 5 unmapped

  function new(string name, uvm_component parent); super.new(name, parent); endfunction

  function void build_phase(uvm_phase phase);
    if (!uvm_config_db#(probe_vif_t)::get(this, "", "probe_vif", pvif)) `uvm_fatal("NOVIF", "no probe_vif")
    reset_values();
  endfunction

  function void reset_values();
    ctrl  = 32'h31; cap = 32'd256; adapt = 32'd32; wm = 32'h0C04;
    tval = '{CL_DEF, CWL_DEF, TRCD_RD_DEF, TRCD_WR_DEF, TRP_DEF, TRPAB_DEF, TRAS_DEF, TRC_DEF, TRRD_S_DEF,
             TRRD_L_DEF, TFAW_DEF, TCCD_S_DEF, TCCD_L_DEF, TWTR_S_DEF, TWTR_L_DEF, TRTW_DEF, TRTP_DEF, TWR_DEF,
             TRFC_DEF, TREFI_DEF, TRFCPB_DEF, TREFIPB_DEF};
  endfunction

  function void err(string tag, string msg); n_errors++; `uvm_error(tag, msg) endfunction

  task run_phase(uvm_phase phase);
    forever begin
      @(posedge pvif.clk);
      if (pvif.rst_n !== 1'b1) reset_values();
    end
  endtask

  static function bit is_wide(int i); return i >= 18; endfunction   // tRFC, tREFI, tRFCpb, tREFIpb

  // Register index for coverage: 0..6 control, 7..28 timing, 29..39 counters; -1 unmapped.
  static function int reg_index(logic [11:0] a);
    if (a[1:0] != 0) return -1;
    if (a <= 12'h018) return int'(a >> 2);
    if (a >= 12'h040 && a < 12'h040 + 4 * mc_ral_pkg::N_TIMING) return 7 + int'((a - 12'h040) >> 2);
    if (a >= 12'h100 && a <= 12'h128) return 7 + mc_ral_pkg::N_TIMING + int'((a - 12'h100) >> 2);
    return -1;
  endfunction

  function logic [31:0] id_value();
    return {8'd1, 8'(BL), 8'(N_BANKS), 8'(PROFILE_ID)};
  endfunction

  function void write(mc_apb_item t);
    int  r = reg_index(t.addr);
    bit  idle_only, ro, bad, exp_err;
    logic [31:0] v;
    n_xfer++;
    if (t.idle_at === 1'b1 && axi_mon.outstanding_before(t.t_end) != 0)
      err("REG-IDLE", $sformatf("idle = 1 with %0d AXI transactions outstanding", axi_mon.outstanding_before(t.t_end)));
    idle_only = (r == 2) || (r >= 7 && r < 7 + mc_ral_pkg::N_TIMING);
    ro        = (r == 0) || (r == 1) || (r >= 7 + mc_ral_pkg::N_TIMING);
    bad       = 0;
    if (t.write && r == 2) bad = (t.wdata[2:1] == 2'd3);
    if (t.write && r == 5) bad = (t.wdata[12:8] == 0) || (t.wdata[12:8] > 16) || (t.wdata[4:0] >= t.wdata[12:8]);
    exp_err   = (r < 0) || (t.write && (ro || (idle_only && !t.idle_at) || bad));
    last_reg  = r;
    last_outcome = (r < 0) ? 5 : !t.write ? 0 : ro ? 4 : (idle_only && !t.idle_at) ? 2 : bad ? 3 : 1;
    if (cov != null) cov.sample_reg(r, last_outcome);
    if (exp_err) n_err_exp++;
    if (last_outcome == 2) n_busy_refused++;
    if (t.slverr != exp_err)
      err("REG-ERR", $sformatf("%s: PSLVERR %0b, expected %0b (idle %0b)", t.convert2string(), t.slverr, exp_err, t.idle_at));
    if (t.write) begin
      if (!exp_err) case (1)
        r == 2:  ctrl  = t.wdata & ((REFPB_EN != 0) ? 32'h7F : 32'h3F);
        r == 3:  cap   = t.wdata & 32'hFFFF;
        r == 4:  adapt = t.wdata & 32'hFFFF;
        r == 5:  wm    = t.wdata & 32'h1F1F;
        r == 6:  if (t.wdata[0]) cnt_cleared = 1;
        r >= 7 && r < 7 + mc_ral_pkg::N_TIMING:
                 tval[r - 7] = t.wdata & (is_wide(r - 7) ? 32'hFFFF : 32'hFF);
        default: ;
      endcase
      return;
    end
    // reads
    case (1)
      r < 0:  v = 32'h0;
      r == 0: v = id_value();
      r == 1: begin check_status(t.rdata); return; end
      r == 2: v = ctrl;
      r == 3: v = cap;
      r == 4: v = adapt;
      r == 5: v = wm;
      r == 6: v = 32'h0;
      r < 7 + mc_ral_pkg::N_TIMING: v = tval[r - 7];
      default: return;                      // counters: checked by the test at the end
    endcase
    if (t.rdata !== v) err("REG-DATA", $sformatf("%s, expected %h", t.convert2string(), v));
  endfunction

  protected function void check_status(logic [31:0] d);
    logic [31:0] v;
    v = {12'b0, 3'b0, 5'(pvif.wq_count), 5'(pvif.rq_count), 4'(pvif.ref_debt), pvif.drain_mode, pvif.idle, pvif.init_done};
    if (d !== v) err("REG-STATUS", $sformatf("STATUS reads %h, the controller state is %h", d, v));
  endfunction

  function void report_phase(uvm_phase phase);
    `uvm_info("REGSB", $sformatf("APB transfers %0d, PSLVERR expected %0d (refused while busy %0d), errors %0d",
                                 n_xfer, n_err_exp, n_busy_refused, n_errors), UVM_LOW)
  endfunction
endclass
