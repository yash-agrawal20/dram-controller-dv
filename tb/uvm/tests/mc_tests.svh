// mc_tests.svh: the tests (spec 6 test list). Every test also gets the base test's checks: scoreboard
// (data, responses, CAS mapping, completion), register checker, DRAM model, SVA, counters.

// ---------------------------------------------------------------- reset / init
// Register reset values after power-on (base test), traffic, a reset in the middle of traffic, init again
// (S05 must cover twice), register reset values again, and traffic after the reset with data checks
// (addresses written since the last idle point are unknown after the reset).
class mc_init_test extends mc_base_test;
  `uvm_component_utils(mc_init_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  task body();
    for (int i = 0; i < 200; i++) send(rand_item(4, 8));
    wait_quiet();
    for (int i = 0; i < 300; i++) send(rand_item(4, 8));
    repeat (400) @(posedge rvif.clk);
    `uvm_info("INIT", $sformatf("reset with %0d transactions outstanding", env.axi.mon.outstanding()), UVM_NONE)
    do_reset(10 + $urandom_range(0, 20));
    wait_quiet();
    hw_reset_check();
    configure();
    for (int i = 0; i < 300; i++) send(rand_item(4, 8));
  endtask
endclass

// ---------------------------------------------------------------- registers
// Every writable register written with legal values and read back (both the RAL mirror and mc_reg_sb
// check), every register read, every refusal: unmapped and unaligned addresses, read-only registers,
// unusable values; CNT_CTRL clears the counters; REFPB_EN reads 0 on profiles without per-bank refresh.
class mc_reg_test extends mc_base_test;
  `uvm_component_utils(mc_reg_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  task body();
    uvm_status_e st;
    uvm_reg_data_t v, d;
    logic [31:0] q; bit e;
    logic [11:0] bad_addr [] = '{12'h01C, 12'h03C, 12'h098, 12'h0FC, 12'h12C, 12'h200, 12'hFFC, 12'h009, 12'h042, 12'h103};
    // writable registers: random legal values, read back with a mirror check
    for (int pass = 0; pass < 3; pass++) begin
      reg_write(env.regs.CTRL, ctrl_word(ctrl_t'({1'($urandom), 1'($urandom), 1'($urandom), 1'($urandom),
                                                  2'($urandom_range(0, 2)), 1'($urandom)})));
      reg_write(env.regs.STARVE_CAP, $urandom_range(1, 16'hFFFF));
      reg_write(env.regs.ADAPT_IDLE, $urandom_range(0, 16'hFFFF));
      begin int hi = $urandom_range(1, 16); reg_write(env.regs.WBUF_WM, (hi << 8) | $urandom_range(0, hi - 1)); end
      foreach (env.regs.timing[i]) begin
        d = env.regs.timing[i].get_reset();
        v = d + $urandom_range(0, d / 4 + 1);           // near the default: keeps the DRAM model's rules sane
        if (i <= 1 && v > 40) v = 40;                    // CL, CWL: + burst < 64 (a_CFG)
        if (i < 18 && v > 255) v = 255;
        reg_write(env.regs.timing[i], v);
      end
      env.regs.mirror(st, UVM_CHECK);
    end
    // every register read (counters and STATUS are volatile: read without a compare)
    foreach (env.regs.counters[i]) reg_read(env.regs.counters[i], v);
    reg_read(env.regs.ID, v);
    reg_read(env.regs.STATUS, v);
    // refusals (mc_reg_sb checks every PSLVERR)
    foreach (bad_addr[i]) begin apb_raw(bad_addr[i], 0, 0, q, e); apb_raw(bad_addr[i], 1, $urandom, q, e); end
    apb_raw(12'h000, 1, $urandom, q, e);                  // ID
    apb_raw(12'h004, 1, $urandom, q, e);                  // STATUS
    for (int i = 0; i < 11; i++) apb_raw(12'h100 + 4 * i, 1, $urandom, q, e);
    apb_raw(12'h008, 1, 32'h6 | 32'h1, q, e);              // page policy 3
    apb_raw(12'h014, 1, 32'h0000_0000, q, e);              // HI = 0
    apb_raw(12'h014, 1, 32'h0000_1100, q, e);              // HI = 17
    apb_raw(12'h014, 1, 32'h0000_0808, q, e);              // LO = HI
    apb_raw(12'h014, 1, 32'h0000_0509, q, e);              // LO > HI
    env.regs.mirror(st, UVM_CHECK);                        // nothing refused changed anything
    // REFPB_EN: reads back only where the profile has per-bank refresh
    apb_raw(12'h008, 1, 32'h71, q, e);
    apb_raw(12'h008, 0, 0, q, e);
    if (q[6] !== (REFPB_EN != 0)) `uvm_error("REG-REFPB", $sformatf("CTRL.refpb_en reads %0b, profile REFPB_EN %0d", q[6], REFPB_EN))
    void'(env.regs.CTRL.predict(q));
    // restore every register, then traffic, then CNT_CTRL clears every counter
    foreach (env.regs.timing[i]) reg_write(env.regs.timing[i], env.regs.timing[i].get_reset());
    configure();
    for (int i = 0; i < 150; i++) send(rand_item(4, 8));
    wait_quiet();
    read_counters();
    if (cnt[0] == 0 || cnt[1] == 0) `uvm_error("REG-CNT", "no reads or writes counted before the clear")
    reg_write(env.regs.CNT_CTRL, 1);
    env.sb.clear_tallies();
    read_counters();
    foreach (cnt[i]) if (i != 5 && cnt[i] != 0) `uvm_error("REG-CNT", $sformatf("counter %0d reads %0d after CNT_CTRL", i, cnt[i]))
    reg_read(env.regs.CNT_CTRL, v);
    for (int i = 0; i < 100; i++) send(rand_item(4, 8));
  endtask
endclass

// ---------------------------------------------------------------- idle-only registers while busy
// CTRL and every timing register written while traffic is outstanding: PSLVERR and value unchanged
// (mc_reg_sb predicts both from `idle`, which it cross-checks with the AXI traffic); the same writes once
// idle are accepted. Restores the defaults at the end.
class mc_reg_busy_test extends mc_base_test;
  `uvm_component_utils(mc_reg_busy_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  task body();
    logic [31:0] q; bit e;
    int refused = 0;
    fork
      for (int i = 0; i < 800; i++) send(rand_item(8, 16));
      begin
        wait (env.axi.mon.outstanding() > 4);
        for (int k = 0; k < 2 * (1 + mc_ral_pkg::N_TIMING); k++) begin
          int r = k % (1 + mc_ral_pkg::N_TIMING);
          logic [11:0] a = (r == 0) ? 12'h008 : 12'h040 + 4 * (r - 1);
          apb_raw(a, 0, 0, q, e);
          apb_raw(a, 1, (r == 0) ? (q ^ 32'h1) : q + 1, q, e);
          refused += e;
        end
      end
    join
    wait_quiet();
    if (refused < 1 + mc_ral_pkg::N_TIMING) `uvm_error("REG-BUSY", $sformatf("only %0d idle-only writes were refused while busy", refused))
    // now idle: rewrite (accepted) and restore the defaults through the register model
    foreach (env.regs.timing[i]) reg_write(env.regs.timing[i], env.regs.timing[i].get_reset());
    configure();
    `uvm_info("BUSY", $sformatf("%0d idle-only writes refused while busy", refused), UVM_NONE)
  endtask
endclass

// ---------------------------------------------------------------- single read and write
// One write and its read-back per bank, one at a time; a partial-strobe write merged with what was there;
// a read of never-written memory (all ones, the DRAM model's value).
class mc_single_test extends mc_base_test;
  `uvm_component_utils(mc_single_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  task body();
    for (int b = 0; b < N_BANKS; b++) begin
      send_wait(mk(AXI_WR, b + 1, b, b % N_COLS, b % NID));
      send_wait(mk(AXI_RD, b + 1, b, b % N_COLS, (b + 1) % NID));
      send_wait(mk(AXI_WR, b + 1, b, b % N_COLS, b % NID, AE_OK, 0));
      send_wait(mk(AXI_RD, b + 1, b, b % N_COLS, b % NID));
    end
    send_wait(mk(AXI_RD, N_ROWS - 1, N_BANKS - 1, N_COLS - 1, 3));
  endtask
endclass

// ---------------------------------------------------------------- row-hit stream
// Every column of one row, written then read twice, many outstanding: almost every request is a row hit.
class mc_row_hit_test extends mc_base_test;
  `uvm_component_utils(mc_row_hit_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  function void adjust_cfg(); cfg.page_policy = 2'd0; endfunction
  task body();
    for (int b = 0; b < 2; b++)
      for (int pass = 0; pass < 3; pass++)
        for (int c = 0; c < N_COLS; c++) send(mk(pass == 0 ? AXI_WR : AXI_RD, 5, b, c, c % NID));
  endtask
  task end_checks();
    super.end_checks();
    if (cnt[2] * 10 < (cnt[0] - cnt[10] + cnt[1]) * 8)
      `uvm_error("PERF-HIT", $sformatf("row-hit stream: only %0d of %0d requests were row hits", cnt[2], cnt[0] - cnt[10] + cnt[1]))
  endtask
endclass

// ---------------------------------------------------------------- row-conflict ping-pong
// Two rows of one bank, alternately, one request at a time with open page: every request after the first
// must close the other row (ROW_CONFLICT).
class mc_row_conflict_test extends mc_base_test;
  `uvm_component_utils(mc_row_conflict_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  function void adjust_cfg(); cfg.page_policy = 2'd0; endfunction
  task body();
    for (int i = 0; i < 64; i++) send_wait(mk(AXI_RD, 10 + i % 2, 1, i % 8, i % NID));
  endtask
  task end_checks();
    super.end_checks();
    if (cnt[4] < 60) `uvm_error("PERF-CONFLICT", $sformatf("ping-pong: %0d of 64 requests were row conflicts", cnt[4]))
  endtask
endclass

// ---------------------------------------------------------------- bank-group interleave
// A sequential stream in the BG-XOR map: consecutive bursts alternate bank groups, so back-to-back CASes
// use tCCD_S (T12) instead of tCCD_L (T13). The test counts CAS pairs that changed bank group; on a
// profile without bank groups it checks that the stream spread over the banks instead.
class mc_bg_interleave_test extends mc_base_test;
  `uvm_component_utils(mc_bg_interleave_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  function void adjust_cfg(); cfg.addr_map = 1'b1; endfunction
  int n_pair, n_diff;
  bit banks_used [int];
  task body();
    bit on = 1, have = 0;
    int pbg;
    fork
      while (on) begin
        @(posedge rvif.clk);
        if (env.dmon.vif.cmd inside {CMD_RD, CMD_RDA}) begin
          banks_used[bidx_of(int'(env.dmon.vif.bg), int'(env.dmon.vif.bank))] = 1;
          if (have) begin n_pair++; n_diff += (pbg != int'(env.dmon.vif.bg)); end
          pbg = int'(env.dmon.vif.bg); have = 1;
        end
      end
    join_none
    for (int i = 0; i < 4 * N_BANKS * 8; i++) begin
      mc_axi_item it = mk(AXI_RD, 0, 0, 0, i % NID);
      it.use_loc = 0; it.addr = axi_addr_t'(i) << OFFSET_BITS; it.shape();
      send(it);
    end
    wait_quiet();
    on = 0;
    `uvm_info("BG", $sformatf("read CAS pairs %0d, %0d changed bank group, %0d banks used", n_pair, n_diff, banks_used.num()), UVM_NONE)
    if (HAS_BG != 0 && n_diff * 2 < n_pair) `uvm_error("BG-INTERLEAVE", "fewer than half of the CAS pairs changed bank group")
    if (banks_used.num() < N_BANKS / 2) `uvm_error("BG-INTERLEAVE", "the stream did not spread over the banks")
  endtask
endclass

// ---------------------------------------------------------------- tFAW stress
// Closed page, reads to every bank round-robin with a new row each time and many outstanding: the
// controller is ACT-bound, so tRRD and (on DDR4, where tFAW > 4 x tRRD) tFAW decide the ACT spacing.
class mc_tfaw_test extends mc_base_test;
  `uvm_component_utils(mc_tfaw_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  function void adjust_cfg(); cfg.page_policy = 2'd1; endfunction
  task body();
    for (int i = 0; i < 40 * N_BANKS; i++) send(mk(AXI_RD, 100 + i / N_BANKS, i % N_BANKS, i % 8, i % NID));
  endtask
endclass

// ---------------------------------------------------------------- refresh under load
// Traffic with open-row streams for 4 refresh intervals: refreshes interrupt open rows (PREA with
// requests queued), the debt stays <= 8 (C01), and at least intervals - 8 refreshes were issued.
class mc_refresh_load_test extends mc_base_test;
  `uvm_component_utils(mc_refresh_load_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  longint unsigned t0, t1;
  task body();
    longint unsigned span = 4 * longint'((cfg.refpb_en && REFPB_EN != 0) ? TREFIPB_DEF * N_BANKS : TREFI_DEF);
    t0 = cycle_now();
    while (cycle_now() - t0 < span) begin
      int row = $urandom_range(0, 3), b = $urandom_range(0, N_BANKS - 1);
      for (int c = 0; c < 8; c++) send(mk(($urandom_range(0, 3) == 0) ? AXI_WR : AXI_RD, row, b, c, $urandom_range(0, NID - 1)));
      throttle(24);
    end
    t1 = cycle_now();
  endtask
  task end_checks();
    longint unsigned need;
    super.end_checks();
    need = (t1 - t0) / ((cfg.refpb_en && REFPB_EN != 0) ? TREFIPB_DEF : TREFI_DEF);
    if (cnt[5] + 9 < need) `uvm_error("REF-LOAD", $sformatf("%0d refreshes in %0d cycles, expected at least %0d - 8", cnt[5], t1 - t0, need))
  endtask
endclass

// ---------------------------------------------------------------- refresh postponement limit
// tREFI shortened so that saturating traffic makes the controller postpone up to the limit: the debt
// reaches 8 and the refresh is forced (cg_refresh forced bin), never beyond (C01). With +NOPOSTPONE the
// debt must stay at 1 or below (a due refresh is not postponed).
class mc_refresh_postpone_test extends mc_base_test;
  `uvm_component_utils(mc_refresh_postpone_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  int max_debt;
  task body();
    bit pb = cfg.refpb_en && (REFPB_EN != 0);
    bit on = 1;
    reg_write(pb ? env.regs.T_TREFIPB : env.regs.T_TREFI, pb ? TRFCPB_DEF * 2 + 40 : TRFC_DEF * 3 + 100);
    fork
      while (on) begin @(posedge rvif.clk); if (int'(pvif.ref_debt) > max_debt) max_debt = int'(pvif.ref_debt); end
    join_none
    // Traffic runs for n_ops requests and, with postponing on, on until the debt reaches 8 (at most 4 x n_ops):
    // how long a fixed count lasts depends on the seed's throughput, and 8 intervals must pass under load.
    for (int i = 0; i < n_ops || (cfg.ref_postpone_en && max_debt < 8 && i < 4 * n_ops); i++) begin
      send(mk(($urandom_range(0, 3) == 0) ? AXI_WR : AXI_RD, $urandom_range(0, 1), $urandom_range(0, N_BANKS - 1),
              $urandom_range(0, 7), $urandom_range(0, NID - 1)));
      throttle(28);
    end
    wait_quiet();
    on = 0;
    reg_write(pb ? env.regs.T_TREFIPB : env.regs.T_TREFI, pb ? TREFIPB_DEF : TREFI_DEF);
    `uvm_info("POSTPONE", $sformatf("highest refresh debt %0d (postponing %s)", max_debt, cfg.ref_postpone_en ? "on" : "off"), UVM_NONE)
    if (cfg.ref_postpone_en && max_debt != 8) `uvm_error("REF-POSTPONE", $sformatf("debt peaked at %0d, never reached the limit 8", max_debt))
    if (!cfg.ref_postpone_en && max_debt > 1) `uvm_error("REF-POSTPONE", $sformatf("postponing off, but the debt reached %0d", max_debt))
  endtask
endclass

// ---------------------------------------------------------------- starvation
// One read to row 1 of bank 0 behind a stream of row hits to row 0 of bank 0 (as in Stage 4). With the cap
// on its latency must stay below cap + 200; with +NOSTARVE it must wait for most of the stream.
class mc_starve_test extends mc_base_test;
  `uvm_component_utils(mc_starve_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  function void set_knobs(); acfg.rready_pct = 100; acfg.bready_pct = 100; endfunction
  task body();
    mc_axi_item victim;
    longint unsigned t0;
    for (int i = 0; i < 8; i++) send(mk(AXI_RD, 0, 0, i, 1 + i % 15));
    victim = mk(AXI_RD, 1, 0, 0, 0);
    send(victim);
    wait (victim.t_addr != 0);
    t0 = victim.t_addr;
    for (int i = 0; i < 400; i++) begin
      send(mk(AXI_RD, 0, 0, i % 8, 1 + i % 15));
      throttle(20);
    end
    wait_quiet();
    `uvm_info("STARVE", $sformatf("victim latency %0d cycles (cap %s, %0d); stream ended at +%0d",
              victim.t_done - victim.t_addr, cfg.starve_en ? "on" : "off", cap, cycle_now() - t0), UVM_NONE)
    if (cfg.starve_en && victim.t_done - victim.t_addr > cap + 200)
      `uvm_error("STARVE", $sformatf("victim waited %0d cycles with the cap on", victim.t_done - victim.t_addr))
    if (!cfg.starve_en && victim.t_done - victim.t_addr < (cycle_now() - t0) / 2)
      `uvm_error("STARVE", "with the cap off the stream did not starve the victim")
  endtask
endclass

// ---------------------------------------------------------------- write drain
// Bursts of writes queued behind slow reads, so the write buffer passes the high watermark: drain mode is
// entered and left (probe), every write is then read back.
class mc_write_drain_test extends mc_base_test;
  `uvm_component_utils(mc_write_drain_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  function void adjust_cfg(); wmhi = 6; wmlo = 2; endfunction
  int n_enter;
  task body();
    bit q = 0, on = 1;
    fork while (on) begin @(posedge rvif.clk); if (pvif.drain_mode && !q) n_enter++; q = pvif.drain_mode; end join_none
    // Reads go first (D13), so a slow batch of row-conflict reads to one bank holds the writes back
    // while they arrive: the write buffer fills past the high watermark and drain mode starts.
    for (int round = 0; round < 12; round++) begin
      for (int i = 0; i < 16; i++) send(mk(AXI_RD, 8 + i % 2, N_BANKS - 1, i, i % NID));
      for (int i = 0; i < 20; i++) send(mk(AXI_WR, round % 4, $urandom_range(0, N_BANKS - 2), i % 16, i % NID, AE_OK, $urandom_range(0, 3) != 0));
      throttle(4);
    end
    wait_quiet();
    for (int r = 0; r < 4; r++) for (int b = 0; b < N_BANKS; b++) for (int c = 0; c < 16; c++) send(mk(AXI_RD, r, b, c, c % NID));
    wait_quiet();
    on = 0;
    `uvm_info("DRAIN", $sformatf("drain mode entered %0d times", n_enter), UVM_NONE)
    if (n_enter == 0) `uvm_error("DRAIN", "drain mode never entered")
  endtask
endclass

// ---------------------------------------------------------------- read-after-write
// Read / write chains on four addresses with many outstanding and no waiting for B: RAW forwarding of full
// writes, ordering behind partial writes, WAR and WAW, all judged by the scoreboard's prefix model.
class mc_raw_test extends mc_base_test;
  `uvm_component_utils(mc_raw_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  task body();
    for (int i = 0; i < n_ops; i++) begin
      int a = $urandom_range(0, 3);
      send(mk(($urandom_range(0, 1) == 0) ? AXI_WR : AXI_RD, 2, a, a, $urandom_range(0, NID - 1), AE_OK, $urandom_range(0, 2) != 0));
      if ($urandom_range(0, 7) == 0) throttle(2);
    end
  endtask
  task end_checks();
    super.end_checks();
    if (env.sb.n_raw_seen == 0) `uvm_error("RAW", "no read returned the data of a write still in flight")
    if (cnt[10] == 0) `uvm_error("RAW", "no read was forwarded from the write buffer")
  endtask
endclass

// ---------------------------------------------------------------- unsupported bursts
// Every unsupported shape (LEN, alignment, range, SIZE, BURST) as reads and writes, mixed with supported
// traffic: SLVERR with ARLEN + 1 zero beats or one SLVERR B, never a DRAM command (scoreboard).
class mc_err_test extends mc_base_test;
  `uvm_component_utils(mc_err_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  task body();
    for (int k = int'(AE_LEN); k <= int'(AE_BURST); k++)
      for (int i = 0; i < 12; i++) begin
        send(mk(i % 2 ? AXI_WR : AXI_RD, i % 4, i % N_BANKS, i, i % NID, axi_err_e'(k)));
        send(rand_item(4, 8));
      end
  endtask
endclass

// ---------------------------------------------------------------- random mixed traffic
// Constrained-random traffic, 16 IDs, a colliding location pool, 3 % unsupported bursts, random
// back-pressure, and (with +RANDCFG, as the regression runs it) a random legal controller configuration.
class mc_random_test extends mc_base_test;
  `uvm_component_utils(mc_random_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  function void set_knobs();
    if (!$test$plusargs("RREADY")) acfg.rready_pct = $urandom_range(50, 100);
    if (!$test$plusargs("BREADY")) acfg.bready_pct = $urandom_range(50, 100);
  endfunction
  task body();
    int rows = $urandom_range(2, 8), cols = $urandom_range(4, 16);
    for (int i = 0; i < n_ops; i++) begin
      send(rand_item(rows, cols, 3, $urandom_range(30, 70)));
      if ($urandom_range(0, 99) == 0) repeat ($urandom_range(50, 500)) @(posedge rvif.clk);   // idle gaps
    end
  endtask
endclass

// ---------------------------------------------------------------- back-pressure
// Long RREADY / BREADY stalls (hundreds of cycles) with random traffic: the read-return credits (D9) must
// hold the DRAM side back without losing data.
class mc_backpressure_test extends mc_base_test;
  `uvm_component_utils(mc_backpressure_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  function void set_knobs(); acfg.rready_pct = 30; acfg.bready_pct = 30; acfg.stall_pct = 5; acfg.stall_len = 300; endfunction
  task body();
    for (int i = 0; i < n_ops; i++) send(rand_item(4, 8, 2));
  endtask
endclass

// ---------------------------------------------------------------- X-check (2-state)
// The simulator used here is 2-state, so this is the 2-state form of the GLS project's X-check: the build
// gives every register without a reset a random power-up value (--x-initial unique, --x-assign unique)
// and the regression runs this test with +verilator+rand+reset+2, so a flop the design forgot to reset
// starts at a random value instead of 0; the agents drive random payload whenever VALID / PSEL is low. The
// test checks that the DRAM bus stays NOP and every response VALID low during reset, then runs traffic
// with the usual checks: a dependence on an unreset flop or on idle-bus payload shows up as a mismatch.
class mc_xcheck_test extends mc_base_test;
  `uvm_component_utils(mc_xcheck_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  task body();
    fork
      begin
        rvif.rst_n <= 1'b0;
        repeat (30) begin
          @(posedge rvif.clk);
          if (env.dmon.vif.cmd != CMD_NOP || acfg.vif.rvalid !== 1'b0 || acfg.vif.bvalid !== 1'b0 || env.dmon.vif.wvalid !== 1'b0)
            `uvm_error("XCHECK", "an output is active during reset")
        end
        rvif.rst_n <= 1'b1;
      end
    join
    env.regs.reset();
    wait_init();
    hw_reset_check();
    configure();
    for (int i = 0; i < n_ops; i++) send(rand_item(4, 8, 2));
  endtask
endclass
