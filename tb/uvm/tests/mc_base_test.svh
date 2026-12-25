// mc_base_test.svh: the feeder sequence and the base test every test extends.
//
// Flow of every test: reset -> wait for init -> register reset values (hw_reset) -> configure from
// plusargs -> body() -> wait until every transaction is answered and the controller is idle -> end checks
// (counters against the testbench's own tallies, STATUS, scoreboard leftovers) -> PASS line.
//
// Configuration plusargs (all tests): +FCFS +CLOSED +ADAPT +XOR +NOPOSTPONE +REFPB +NOSTARVE +CAP=<n>
//   +WMLO=<n> +WMHI=<n> +ADAPTK=<n> +TREFI=<n> +TREFIPB=<n> +RANDCFG (random legal configuration)
//   +N=<ops> (traffic length where a test has one), +RREADY=<pct> +BREADY=<pct> +STALL=<per mille>

// Sends items handed to it through a mailbox, so a test can keep many transactions in flight.
class mc_axi_feeder_seq extends uvm_sequence #(mc_axi_item);
  `uvm_object_utils(mc_axi_feeder_seq)
  mailbox #(mc_axi_item) mb = new();
  function new(string name = "mc_axi_feeder_seq"); super.new(name); endfunction
  task body();
    mc_axi_item it;
    forever begin
      mb.get(it);
      start_item(it);
      finish_item(it);
    end
  endtask
endclass

class mc_apb_raw_seq extends uvm_sequence #(mc_apb_item);
  `uvm_object_utils(mc_apb_raw_seq)
  logic [11:0] addr; bit write; logic [31:0] wdata, rdata; bit slverr;
  function new(string name = "mc_apb_raw_seq"); super.new(name); endfunction
  task body();
    mc_apb_item it = mc_apb_item::type_id::create("it");
    start_item(it);
    it.addr = addr; it.write = write; it.wdata = wdata;
    finish_item(it);
    rdata = it.rdata; slverr = it.slverr;
  endtask
endclass

class mc_base_test extends uvm_test;
  `uvm_component_utils(mc_base_test)
  mc_env            env;
  mc_axi_cfg        acfg;
  mc_apb_cfg        pcfg;
  probe_vif_t       pvif;
  virtual mc_rst_if rvif;
  mc_axi_feeder_seq feeder;
  ctrl_t            cfg;
  int unsigned      cap = 256, wmlo = 4, wmhi = 12, adapt_k = 32, n_ops = 1500;
  bit               xor_map;
  int unsigned      quiet_limit = 2_000_000;
  mc_axi_item       sent [$];         // every item this test sent (for tests that look at results)

  function new(string name, uvm_component parent); super.new(name, parent); endfunction

  function void build_phase(uvm_phase phase);
    acfg = mc_axi_cfg::type_id::create("acfg");
    pcfg = mc_apb_cfg::type_id::create("pcfg");
    if (!uvm_config_db#(axi_vif_t)::get(this, "", "axi_vif", acfg.vif)) `uvm_fatal("NOVIF", "no axi_vif")
    if (!uvm_config_db#(apb_vif_t)::get(this, "", "apb_vif", pcfg.vif)) `uvm_fatal("NOVIF", "no apb_vif")
    if (!uvm_config_db#(probe_vif_t)::get(this, "", "probe_vif", pvif)) `uvm_fatal("NOVIF", "no probe_vif")
    if (!uvm_config_db#(virtual mc_rst_if)::get(this, "", "rst_vif", rvif)) `uvm_fatal("NOVIF", "no rst_vif")
    void'($value$plusargs("RREADY=%d", acfg.rready_pct));
    void'($value$plusargs("BREADY=%d", acfg.bready_pct));
    void'($value$plusargs("STALL=%d", acfg.stall_pct));
    void'($value$plusargs("N=%d", n_ops));
    set_knobs();
    uvm_top.set_timeout(2s, 1);                      // 200 M cycles: a hang ends the run with a fatal
    begin                                              // +MAX_ERRORS=n: end the run after n errors (mutation
      int unsigned max_err;                            // runs; +UVM_MAX_QUIT_COUNT needs the DPI command line)
      if ($value$plusargs("MAX_ERRORS=%d", max_err)) uvm_report_server::get_server().set_max_quit_count(max_err);
    end
    uvm_config_db#(mc_axi_cfg)::set(this, "env.axi", "cfg", acfg);
    uvm_config_db#(mc_apb_cfg)::set(this, "env.apb", "cfg", pcfg);
    env = mc_env::type_id::create("env", this);
  endfunction

  virtual function void set_knobs(); endfunction     // tests adjust agent knobs here

  // ---------------------------------------------------------------- run
  task run_phase(uvm_phase phase);
    phase.raise_objection(this);
    feeder = mc_axi_feeder_seq::type_id::create("feeder");
    fork feeder.start(env.axi.sqr); join_none
    do_reset(20);
    hw_reset_check();
    configure();
    body();
    wait_quiet();
    end_checks();
    phase.drop_objection(this);
  endtask

  virtual task body(); endtask

  task do_reset(int cycles);
    rvif.rst_n <= 1'b0;
    repeat (cycles) @(posedge rvif.clk);
    rvif.rst_n <= 1'b1;
    env.regs.reset();
    wait_init();
  endtask

  // Every `disable fork` sits in its own isolating fork, so it never kills the feeder sequence or a
  // test's background monitor, which are children of the same run_phase process.
  task wait_init();
    fork begin
      fork
        wait (pvif.init_done === 1'b1);
        begin repeat (100000) @(posedge rvif.clk); `uvm_fatal("INIT", "init_done never rose") end
      join_any
      disable fork;
    end join
    @(posedge rvif.clk);
  endtask

  // Reset values of every non-volatile register field, through the register model.
  task hw_reset_check();
    uvm_reg_hw_reset_seq s = uvm_reg_hw_reset_seq::type_id::create("hw_reset");
    s.model = env.regs;
    s.start(null);
  endtask

  // ---------------------------------------------------------------- registers
  // An idle-only register write is refused (PSLVERR) while a refresh runs, even with no traffic, so a
  // refused write is retried for a while; mc_reg_sb has already checked that each refusal was right.
  task reg_write(uvm_reg r, uvm_reg_data_t v, bit must_ok = 1);
    uvm_status_e st;
    for (int t = 0; t < 200; t++) begin
      r.write(st, v);
      if (st == UVM_IS_OK || !must_ok) break;
      repeat (64) @(posedge rvif.clk);
    end
    if (must_ok && st != UVM_IS_OK) `uvm_error("TB-REG", $sformatf("write %s = %0h refused 200 times", r.get_name(), v))
  endtask
  task reg_read(uvm_reg r, output uvm_reg_data_t v);
    uvm_status_e st;
    r.read(st, v);
    if (st != UVM_IS_OK) `uvm_error("TB-REG", $sformatf("read %s refused", r.get_name()))
  endtask
  task apb_raw(logic [11:0] a, bit w, logic [31:0] d, output logic [31:0] q, output bit e);
    mc_apb_raw_seq s = mc_apb_raw_seq::type_id::create("raw");
    s.addr = a; s.write = w; s.wdata = d;
    s.start(env.apb.sqr);
    q = s.rdata; e = s.slverr;
  endtask

  function logic [31:0] ctrl_word(ctrl_t c);
    return 32'({c.refpb_en, c.ref_postpone_en, c.starve_en, c.addr_map, c.page_policy, c.sched_mode});
  endfunction

  // Plusargs (or +RANDCFG) -> registers. Writes only while idle, so each must be accepted.
  task configure();
    int unsigned v;
    cfg = CTRL_DEF;
    if ($test$plusargs("RANDCFG")) randomize_cfg();
    if ($test$plusargs("FCFS"))       cfg.sched_mode = 1'b0;
    if ($test$plusargs("CLOSED"))     cfg.page_policy = 2'd1;
    if ($test$plusargs("ADAPT"))      cfg.page_policy = 2'd2;
    if ($test$plusargs("XOR"))        cfg.addr_map = 1'b1;
    if ($test$plusargs("NOPOSTPONE")) cfg.ref_postpone_en = 1'b0;
    if ($test$plusargs("REFPB"))      cfg.refpb_en = 1'b1;
    if ($test$plusargs("NOSTARVE"))   cfg.starve_en = 1'b0;
    void'($value$plusargs("CAP=%d", cap));
    void'($value$plusargs("WMLO=%d", wmlo));
    void'($value$plusargs("WMHI=%d", wmhi));
    void'($value$plusargs("ADAPTK=%d", adapt_k));
    adjust_cfg();
    if (REFPB_EN == 0) cfg.refpb_en = 1'b0;
    reg_write(env.regs.CTRL, ctrl_word(cfg));
    reg_write(env.regs.STARVE_CAP, cap);
    reg_write(env.regs.ADAPT_IDLE, adapt_k);
    reg_write(env.regs.WBUF_WM, (wmhi << 8) | wmlo);
    if ($value$plusargs("TREFI=%d", v))   reg_write(env.regs.T_TREFI, v);
    if ($value$plusargs("TREFIPB=%d", v)) reg_write(env.regs.T_TREFIPB, v);
    xor_map = cfg.addr_map;
    `uvm_info("CFG", $sformatf("profile %0d: sched %s, page %0d, map %s, postpone %0d, refpb %0d, cap %s %0d, wm %0d/%0d, adapt %0d",
              PROFILE_ID, cfg.sched_mode ? "FR-FCFS" : "FCFS", cfg.page_policy, cfg.addr_map ? "XOR" : "RoBaCo",
              cfg.ref_postpone_en, cfg.refpb_en, cfg.starve_en ? "on" : "off", cap, wmlo, wmhi, adapt_k), UVM_NONE)
  endtask

  virtual function void adjust_cfg(); endfunction   // tests force settings here

  function void randomize_cfg();
    cfg.sched_mode      = ($urandom_range(0, 3) != 0);
    cfg.page_policy     = 2'($urandom_range(0, 2));
    cfg.addr_map        = 1'($urandom_range(0, 1));
    cfg.ref_postpone_en = ($urandom_range(0, 3) != 0);
    cfg.refpb_en        = 1'($urandom_range(0, 1));
    cfg.starve_en       = ($urandom_range(0, 3) != 0);
    cap     = $urandom_range(32, 1024);
    wmhi    = $urandom_range(2, 16);
    wmlo    = $urandom_range(0, wmhi - 1);
    adapt_k = $urandom_range(1, 128);
  endfunction

  // ---------------------------------------------------------------- traffic helpers
  function mc_axi_item mk(axi_kind_e k, int row, int b, int col, int id = 0, axi_err_e e = AE_OK, bit full = 1);
    mc_axi_item it = mc_axi_item::type_id::create("it");
    it.kind = k; it.id = ID_W'(id); it.err = e; it.full_strb = full;
    it.row = row; it.bidx = b; it.col = col; it.xor_map = xor_map; it.use_loc = 1;
    it.addr_delay = 0; it.w_gap = 0;
    it.post_randomize();
    return it;
  endfunction

  task send(mc_axi_item it);
    if (feeder.mb.num() > 20000)       // a send loop that never waits would otherwise eat the host's memory
      `uvm_fatal("TB-RUNAWAY", "more than 20000 items queued in the feeder: a send loop does not wait")
    sent.push_back(it);
    feeder.mb.put(it);
  endtask

  // Wait until at most n transactions are queued or in flight (mailbox + driver). A loop that throttles on
  // the driver alone never advances time once the driver is full, and fills the mailbox without bound.
  task throttle(int unsigned n);
    while (feeder.mb.num() + env.axi.drv.n_out > n) @(posedge rvif.clk);
  endtask

  task send_wait(mc_axi_item it);
    send(it);
    fork begin
      fork
        wait (it.done || it.aborted);
        begin repeat (200000) @(posedge rvif.clk); `uvm_fatal("TB-WAIT", $sformatf("no response: %s", it.convert2string())) end
      join_any
      disable fork;
    end join
  endtask

  // A constrained-random item over a location pool. The solver picks the location, ID, strobe class and
  // delays; the read share and the unsupported share are then applied with $urandom (fixed-weight `dist`
  // only, which is what Verilator's solver interface handles reliably), and the item is shaped again.
  function mc_axi_item rand_item(int rows, int cols, int err_pct = 0, int rd_pct = 55, int ids = NID);
    mc_axi_item it = mc_axi_item::type_id::create("it");
    it.xor_map = xor_map;
    if (!it.randomize() with { row < rows; col < cols; bidx < N_BANKS; id < ids; })
      `uvm_fatal("RAND", "rand_item: randomize() failed (is z3 on PATH?)")
    it.kind = ($urandom_range(0, 99) < rd_pct) ? AXI_RD : AXI_WR;
    if (err_pct != 0 && $urandom_range(0, 99) < err_pct) it.err = axi_err_e'($urandom_range(int'(AE_LEN), int'(AE_BURST)));
    it.post_randomize();
    return it;
  endfunction

  task wait_quiet();
    fork begin
      fork
        wait (env.axi.drv.n_out == 0 && env.axi.drv.ar_q.size() == 0 && env.axi.drv.aw_q.size() == 0
              && feeder.mb.num() == 0 && env.axi.mon.outstanding() == 0 && pvif.idle === 1'b1);
        begin repeat (quiet_limit) @(posedge rvif.clk);
              `uvm_fatal("TB-QUIET", $sformatf("traffic not finished after %0d cycles (%0d outstanding)",
                                               quiet_limit, env.axi.mon.outstanding())) end
      join_any
      disable fork;
    end join
    repeat (4) @(posedge rvif.clk);
  endtask

  // ---------------------------------------------------------------- end checks
  uvm_reg_data_t cnt [11];
  task read_counters();
    int lo, hi;
    for (int i = 0; i < 11; i++) begin
      if (i == 5) lo = int'(env.sb.n_ref_bus);
      reg_read(env.regs.counters[i], cnt[i]);
      if (i == 5) hi = int'(env.sb.n_ref_bus);
      if (i == 5 && (int'(cnt[5]) < lo || int'(cnt[5]) > hi + 1))
        `uvm_error("CNT", $sformatf("REF_COUNT %0d, the bus showed %0d..%0d refreshes", cnt[5], lo, hi))
    end
  endtask

  virtual task end_checks();
    uvm_reg_data_t st;
    reg_read(env.regs.STATUS, st);         // mc_reg_sb compares it with the controller state, error bits 0
    read_counters();
    if (cnt[0] != env.sb.n_rd_ok) `uvm_error("CNT", $sformatf("RD_COUNT %0d, the bus carried %0d supported reads", cnt[0], env.sb.n_rd_ok))
    if (cnt[1] != env.sb.n_wr_ok) `uvm_error("CNT", $sformatf("WR_COUNT %0d, the bus carried %0d supported writes", cnt[1], env.sb.n_wr_ok))
    if (cnt[2] + cnt[3] + cnt[4] != cnt[0] - cnt[10] + cnt[1])
      `uvm_error("CNT", $sformatf("HIT %0d + MISS %0d + CONFLICT %0d != reads %0d - forwarded %0d + writes %0d",
                                  cnt[2], cnt[3], cnt[4], cnt[0], cnt[10], cnt[1]))
    if ((cnt[8] << 32 | cnt[7]) != env.sb.lat_sum)
      `uvm_error("CNT", $sformatf("RD_LAT_SUM %0d, the bus shows %0d", cnt[8] << 32 | cnt[7], env.sb.lat_sum))
    if (cnt[10] != env.sb.n_fwd_probe)
      `uvm_error("CNT", $sformatf("RAW_FORWARDS %0d, forward events %0d", cnt[10], env.sb.n_fwd_probe))
    env.sb.check_end(cnt[10]);
    `uvm_info("END", $sformatf("reads %0d (+%0d unsupported) writes %0d (+%0d) hit %0d miss %0d conflict %0d ref %0d postponed %0d starve %0d fwd %0d",
              env.sb.n_rd_ok, env.sb.n_rd_err, env.sb.n_wr_ok, env.sb.n_wr_err, cnt[2], cnt[3], cnt[4], cnt[5], cnt[6],
              cnt[9], cnt[10]), UVM_NONE)
  endtask

  function void report_phase(uvm_phase phase);
    uvm_report_server rs = uvm_report_server::get_server();
    if (rs.get_severity_count(UVM_ERROR) == 0 && rs.get_severity_count(UVM_FATAL) == 0)
      $display("MC_TB_RESULT: PASS");
    else
      $display("MC_TB_RESULT: FAIL");
  endfunction
endclass
