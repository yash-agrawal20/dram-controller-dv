// mc_coverage.svh: functional coverage, one covergroup per bullet of the spec 6 coverage plan.
//
// Sources: the DRAM command monitor, the AXI and APB monitors, the scoreboard's "read saw an in-flight
// write" events, and the probe (controller state and event pulses, the command-bus checker's "rule met
// at exactly its minimum gap" bits). Nothing here judges correctness: that is the scoreboards' and the
// assertions' job. Illegal combinations are not coverage goals: they are folded into an `other` value in
// code and ignored (they are assertion territory, S01-S04 and C-rules), never declared as illegal_bins,
// because Verilator ends the run at an illegal bin. Every bin that cannot be hit on a profile is listed
// with its reason in scripts/cov_report.py, which builds docs/coverage_report.md.
//
// Every covergroup prints "FCOV <name> samples=<n> pct=<p>" at the end of the run (non-vacuity evidence).

typedef enum { PR_ACT_IDLE, PR_RD_ACTIVE, PR_WR_ACTIVE, PR_RDA_ACTIVE, PR_WRA_ACTIVE, PR_PRE_ACTIVE,
               PR_PREA_SOME_OPEN, PR_REF_ALL_IDLE, PR_REFPB_IDLE, PR_OTHER } cmd_pair_e;
typedef enum { AC_HIT, AC_MISS, AC_CONFLICT } acc_e;
typedef enum { TA_RD2WR_SAME, TA_RD2WR_DIFF, TA_WR2RD_SAME, TA_WR2RD_DIFF, TA_NONE } turn_e;
typedef enum { WB_DRAIN_ENTER, WB_DRAIN_EXIT, WB_AT_HIGH_WM, WB_FORWARD, WB_RAW_SEEN } wbuf_e;
typedef enum { SC_OUT_OF_ORDER, SC_STARVE_SERVED, SC_HOL_ENTERED } sched_e;
typedef enum { AXC_OK, AXC_LEN, AXC_ALIGN, AXC_RANGE, AXC_SIZE, AXC_BURST } axc_e;

class mc_coverage extends uvm_component;
  `uvm_component_utils(mc_coverage)
  `uvm_analysis_imp_decl(_ccmd)
  `uvm_analysis_imp_decl(_crsp)
  `uvm_analysis_imp_decl(_craw)
  uvm_analysis_imp_ccmd #(mc_dram_cmd, mc_coverage) cmd_imp;
  uvm_analysis_imp_crsp #(mc_axi_item, mc_coverage) rsp_imp;
  uvm_analysis_imp_craw #(mc_axi_item, mc_coverage) raw_imp;
  probe_vif_t    pvif;
  mc_axi_monitor axi_mon;
  bank_state_e   st_cur [N_BANKS], st_prev [N_BANKS];   // bank states sampled at cur_t and the edge before
  longint unsigned cur_t;                 // a command seen at edge t was issued from the state at t - 1
  int unsigned   n_samples [string];
  static mc_coverage inst;

  // ---- command type x bank state (legal combinations) ----
  covergroup cg_cmd_state with function sample(cmd_pair_e p);
    cp_pair: coverpoint p { bins pair[] = {[PR_ACT_IDLE:PR_REFPB_IDLE]}; ignore_bins other = {PR_OTHER}; }
  endgroup
  // ---- access case per request x page policy (and scheduler) ----
  covergroup cg_access with function sample(acc_e a, int pp, bit frfcfs);
    cp_acc:  coverpoint a;
    cp_pp:   coverpoint pp { bins open = {0}; bins closed = {1}; bins adaptive = {2}; }
    cp_mode: coverpoint frfcfs { bins fcfs = {0}; bins frfcfs = {1}; }
    x_acc_pp: cross cp_acc, cp_pp;
    x_acc_mode: cross cp_acc, cp_mode;
  endgroup
  // ---- refresh: issued at debt 1 (on time) .. 8 (forced), per mode; postponement depth; collisions ----
  covergroup cg_refresh with function sample(int debt, bit pb, bit urgent);
    cp_debt:   coverpoint debt { bins d[] = {[1:8]}; }
    cp_mode:   coverpoint pb { bins all_bank = {0}; bins per_bank = {1}; }
    cp_forced: coverpoint urgent { bins due = {0}; bins forced = {1}; }
    x_debt_mode: cross cp_debt, cp_mode;
  endgroup
  covergroup cg_postpone with function sample(int depth);
    cp_depth: coverpoint depth { bins owed[] = {[2:8]}; }
  endgroup
  covergroup cg_ref_collide with function sample(bit traffic);
    cp_prea_for_ref: coverpoint traffic { bins rows_open_no_traffic = {0}; bins rows_open_with_traffic = {1}; }
  endgroup
  // ---- scheduler ----
  covergroup cg_sched with function sample(sched_e e);
    cp_ev: coverpoint e;
  endgroup
  // ---- write buffer ----
  covergroup cg_wbuf with function sample(wbuf_e e);
    cp_ev: coverpoint e;
  endgroup
  // ---- timing rules met at exactly their minimum gap (tFAW window full = T15) ----
  covergroup cg_tight with function sample(int r);
    cp_rule: coverpoint r { bins t[] = {[0:32]}; }
  endgroup
  // ---- turnarounds ----
  covergroup cg_turn with function sample(turn_e t);
    cp_turn: coverpoint t { bins tt[] = {[TA_RD2WR_SAME:TA_WR2RD_DIFF]}; ignore_bins none = {TA_NONE}; }
  endgroup
  // ---- registers: every register read, every writable one written, every refusal ----
  covergroup cg_reg_read with function sample(int r);
    cp_reg: coverpoint r { bins r[] = {[0:39]}; }
  endgroup
  covergroup cg_reg_write with function sample(int r);
    cp_reg: coverpoint r { bins w[] = {[2:28]}; }
  endgroup
  covergroup cg_reg_busy with function sample(int r);
    cp_reg: coverpoint r { bins ctrl = {2}; bins timing[] = {[7:28]}; }
  endgroup
  covergroup cg_reg_refused with function sample(int outcome, int r);
    cp_out: coverpoint outcome { bins bad_value = {3}; bins read_only = {4}; bins unmapped = {5}; }
    cp_val: coverpoint r iff (outcome == 3) { bins ctrl_page3 = {2}; bins wbuf_wm = {5}; }
  endgroup
  // ---- AXI ----
  covergroup cg_axi with function sample(axi_kind_e k, axc_e c, int id, int depth);
    cp_kind:  coverpoint k;
    cp_class: coverpoint c;
    x_kind_class: cross cp_kind, cp_class;
    cp_id:    coverpoint id { bins id[] = {[0:NID-1]}; }
    x_kind_id: cross cp_kind, cp_id;
    cp_depth: coverpoint depth { bins one = {1}; bins few = {[2:4]}; bins some = {[5:8]}; bins many = {[9:16]};
                                 bins lots = {[17:$]}; }
  endgroup

  function new(string name, uvm_component parent);
    super.new(name, parent);
    cmd_imp = new("cmd_imp", this); rsp_imp = new("rsp_imp", this); raw_imp = new("raw_imp", this);
    cg_cmd_state = new(); cg_access = new(); cg_refresh = new(); cg_postpone = new(); cg_ref_collide = new();
    cg_sched = new(); cg_wbuf = new(); cg_tight = new(); cg_turn = new(); cg_reg_read = new();
    cg_reg_write = new(); cg_reg_busy = new(); cg_reg_refused = new(); cg_axi = new();
    inst = this;
  endfunction

  function void build_phase(uvm_phase phase);
    if (!uvm_config_db#(probe_vif_t)::get(this, "", "probe_vif", pvif)) `uvm_fatal("NOVIF", "no probe_vif")
  endfunction

  function void count(string g); n_samples[g] = n_samples.exists(g) ? n_samples[g] + 1 : 1; endfunction

  // ---------------------------------------------------------------- DRAM commands
  function void write_ccmd(mc_dram_cmd c);
    cmd_pair_e p = PR_OTHER;
    bank_state_e st [N_BANKS];
    bank_state_e s;
    bit any_active = 0, all_idle = 1;
    // this process and run_phase both wake at the edge: take the sample from the edge before c.t
    if (cur_t == c.t) st = st_prev; else st = st_cur;
    s = (c.bidx < N_BANKS) ? st[c.bidx] : BS_IDLE;
    foreach (st[b]) begin
      if (st[b] == BS_ACTIVE) any_active = 1;
      if (st[b] != BS_IDLE) all_idle = 0;
    end
    case (c.cmd)
      CMD_ACT:   if (s == BS_IDLE)   p = PR_ACT_IDLE;
      CMD_RD:    if (s == BS_ACTIVE) p = PR_RD_ACTIVE;
      CMD_WR:    if (s == BS_ACTIVE) p = PR_WR_ACTIVE;
      CMD_RDA:   if (s == BS_ACTIVE) p = PR_RDA_ACTIVE;
      CMD_WRA:   if (s == BS_ACTIVE) p = PR_WRA_ACTIVE;
      CMD_PRE:   if (s == BS_ACTIVE) p = PR_PRE_ACTIVE;
      CMD_PREA:  if (any_active)     p = PR_PREA_SOME_OPEN;
      CMD_REF:   if (all_idle)       p = PR_REF_ALL_IDLE;
      CMD_REFPB: if (s == BS_IDLE)   p = PR_REFPB_IDLE;
      default: ;
    endcase
    if (c.cmd != CMD_MRS) begin cg_cmd_state.sample(p); count("cg_cmd_state"); end
    if (c.cmd == CMD_PREA && (pvif.ref_due || pvif.ref_urgent)) begin
      cg_ref_collide.sample(pvif.rq_count != 0 || pvif.wq_count != 0); count("cg_ref_collide");
    end
    if (is_cas(c.cmd) && c.have_prev_cas && is_wr(c.cmd) != c.prev_cas_wr) begin
      bit same = (c.bg == c.prev_cas_bg);
      cg_turn.sample(c.prev_cas_wr ? (same ? TA_WR2RD_SAME : TA_WR2RD_DIFF) : (same ? TA_RD2WR_SAME : TA_RD2WR_DIFF));
      count("cg_turn");
    end
  endfunction

  // ---------------------------------------------------------------- AXI / APB / scoreboard
  function void write_crsp(mc_axi_item it);
    axc_e c = AXC_OK;
    if (!it.supported()) begin
      if (it.burst != 2'b01) c = AXC_BURST;
      else if (it.size != 3'd3) c = AXC_SIZE;
      else if (it.len != 8'(AXI_BEATS - 1)) c = AXC_LEN;
      else if (it.addr[OFFSET_BITS-1:0] != 0) c = AXC_ALIGN;
      else c = AXC_RANGE;
    end
    cg_axi.sample(it.kind, c, int'(it.id), int'(axi_mon.outstanding()) + 1); count("cg_axi");
  endfunction

  // Called by mc_reg_sb once it has classified the transfer (analysis ports deliver in name order, so a
  // subscription here could see the transfer before the checker did).
  function void sample_reg(int r, int o);
    if (o == 0 && r >= 0) begin cg_reg_read.sample(r); count("cg_reg_read"); end
    if (o == 1) begin cg_reg_write.sample(r); count("cg_reg_write"); end
    if (o == 2) begin cg_reg_busy.sample(r); count("cg_reg_busy"); end
    if (o >= 3) begin cg_reg_refused.sample(o, r); count("cg_reg_refused"); end
  endfunction

  function void write_craw(mc_axi_item it);
    cg_wbuf.sample(WB_RAW_SEEN); count("cg_wbuf");
  endfunction

  // ---------------------------------------------------------------- per-cycle probe events
  task run_phase(uvm_phase phase);
    bit drain_q = 0, hol_q = 0;
    forever begin
      @(posedge pvif.clk);
      if (pvif.rst_n !== 1'b1) begin
        drain_q = 0; hol_q = 0;
        foreach (st_cur[b]) begin st_cur[b] = BS_IDLE; st_prev[b] = BS_IDLE; end
        continue;
      end
      if (pvif.ev.hit || pvif.ev.miss || pvif.ev.conflict) begin
        cg_access.sample(pvif.ev.hit ? AC_HIT : pvif.ev.miss ? AC_MISS : AC_CONFLICT, int'(pvif.ctrl.page_policy),
                         pvif.ctrl.sched_mode);
        count("cg_access");
      end
      if (pvif.ev.refresh) begin
        cg_refresh.sample(int'(pvif.ref_debt), pvif.ctrl.refpb_en && (REFPB_EN != 0), pvif.ref_urgent);
        count("cg_refresh");
      end
      if (pvif.ev.postponed) begin cg_postpone.sample(int'(pvif.ref_debt) + 1); count("cg_postpone"); end
      if (pvif.deq && !pvif.deq_oldest) begin cg_sched.sample(SC_OUT_OF_ORDER); count("cg_sched"); end
      if (pvif.ev.starve) begin cg_sched.sample(SC_STARVE_SERVED); count("cg_sched"); end
      if (pvif.hol_mode && !hol_q && pvif.ctrl.sched_mode) begin cg_sched.sample(SC_HOL_ENTERED); count("cg_sched"); end
      if (pvif.drain_mode && !drain_q) begin cg_wbuf.sample(WB_DRAIN_ENTER); count("cg_wbuf"); end
      if (!pvif.drain_mode && drain_q) begin cg_wbuf.sample(WB_DRAIN_EXIT); count("cg_wbuf"); end
      if (pvif.wq_count == pvif.pol.wm_hi) begin cg_wbuf.sample(WB_AT_HIGH_WM); count("cg_wbuf"); end
      if (pvif.ev.fwd) begin cg_wbuf.sample(WB_FORWARD); count("cg_wbuf"); end
      for (int r = 0; r < 33; r++) if (pvif.tchk_tight[r]) begin cg_tight.sample(r); count("cg_tight"); end
      drain_q = pvif.drain_mode; hol_q = pvif.hol_mode;
      st_prev = st_cur;
      foreach (st_cur[b]) st_cur[b] = pvif.bank_state[b];
      cur_t = cycle_now();
    end
  endtask

  // FCOV lines at every end of simulation (tb_top's final block), also after an abnormal end.
  static function void final_dump();
    if (inst == null) return;
    inst.dump();
  endfunction
  function void dump();
    string g;
    $display("FCOV cg_cmd_state samples=%0d pct=%0.1f", get_n("cg_cmd_state"), cg_cmd_state.get_coverage());
    $display("FCOV cg_access samples=%0d pct=%0.1f", get_n("cg_access"), cg_access.get_coverage());
    $display("FCOV cg_refresh samples=%0d pct=%0.1f", get_n("cg_refresh"), cg_refresh.get_coverage());
    $display("FCOV cg_postpone samples=%0d pct=%0.1f", get_n("cg_postpone"), cg_postpone.get_coverage());
    $display("FCOV cg_ref_collide samples=%0d pct=%0.1f", get_n("cg_ref_collide"), cg_ref_collide.get_coverage());
    $display("FCOV cg_sched samples=%0d pct=%0.1f", get_n("cg_sched"), cg_sched.get_coverage());
    $display("FCOV cg_wbuf samples=%0d pct=%0.1f", get_n("cg_wbuf"), cg_wbuf.get_coverage());
    $display("FCOV cg_tight samples=%0d pct=%0.1f", get_n("cg_tight"), cg_tight.get_coverage());
    $display("FCOV cg_turn samples=%0d pct=%0.1f", get_n("cg_turn"), cg_turn.get_coverage());
    $display("FCOV cg_reg_read samples=%0d pct=%0.1f", get_n("cg_reg_read"), cg_reg_read.get_coverage());
    $display("FCOV cg_reg_write samples=%0d pct=%0.1f", get_n("cg_reg_write"), cg_reg_write.get_coverage());
    $display("FCOV cg_reg_busy samples=%0d pct=%0.1f", get_n("cg_reg_busy"), cg_reg_busy.get_coverage());
    $display("FCOV cg_reg_refused samples=%0d pct=%0.1f", get_n("cg_reg_refused"), cg_reg_refused.get_coverage());
    $display("FCOV cg_axi samples=%0d pct=%0.1f", get_n("cg_axi"), cg_axi.get_coverage());
  endfunction
  function int unsigned get_n(string g); return n_samples.exists(g) ? n_samples[g] : 0; endfunction
endclass
