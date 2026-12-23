// tb_lite: Stage 4 directed bench for mc_lite (AXI4 + APB3), with the checking DRAM model behind it.
// (No UVM; the UVM environment is Stage 6.)
//
// Configuration plusargs (written over APB after init):
//   +FCFS +CLOSED +ADAPT +XOR +NOPOSTPONE +REFPB +NOSTARVE +CAP=<n> +WMLO=<n> +WMHI=<n>
// Test plusargs: +TEST=random (default) | starve,  +N=<ops> +SEED=<n> +ERR=<percent unsupported bursts>
//                +TRACE (print every DRAM command except row-0 reads, with the scheduler's oldest wait)
//                +TREFI=<n> +TREFIPB=<n> (write T_TREFI / T_TREFIPB: refresh stress, debt reaches the limit)
// Negative control for the controller assertions (Stage 5): +INJECT=C01|C02|C05 forces a fault into the
// controller so that its rule breaks. The run must then FAIL with that SVA rule among the failures:
//   C01  refresh never urgent (ref_urgent forced low): the refresh debt passes 8;
//   C02  the cap never engages (the scheduler's `starving` forced low), with +TEST=starve;
//   C05  no same-ID ordering (the scheduler's id_blk forced low): reads of one ID overtake each other.
//
// random: N random AXI reads/writes (16 IDs, 4 rows x all banks x 8 columns, 25 % partial strobes, a few
// unsupported bursts), many reads outstanding, random R/B back-pressure. Checks:
//   - every read returns the reference data with OKAY, or SLVERR with ARLEN+1 zero beats if unsupported;
//     responses of one ID in request order; every write gets B (SLVERR if unsupported);
//   - the reference memory: a read sees every write whose B came before its AR, and no write issued after
//     its AR (the bench never has a read and a write to one address both unanswered, except a read issued
//     first, which the controller keeps first);
//   - the DRAM model reports no violation; the controller's error flags stay 0;
//   - registers: ID, PSLVERR for an unmapped address, a read-only register, a bad WBUF_WM and a timing
//     write while busy (value unchanged); a timing write while idle reads back;
//   - counters: RD_COUNT / WR_COUNT match the bench, HIT + MISS + CONFLICT = DRAM-served requests,
//     REF_COUNT matches the model's REF + REFpb, RAW_FORWARDS matches the read-queue releases.
// starve: one read to row 1 of bank 0 (ID 0) behind a stream of row hits to row 0 of bank 0 (IDs 1-15).
//   With the cap on, its latency must stay below cap + 200 cycles (precharge, activate, CL and at most
//   RFD = 8 responses ahead of it on R); with +NOSTARVE it must wait for the stream (latency above half
//   the stream's length). Prints both numbers. (A bound of cap + 400 let BUG-001 pass: 602 on HBM2.)
`timescale 1ns/1ps
module tb_lite;
  import mc_cfg_pkg::*;
  import mc_pkg::*;

  logic clk = 1'b0, rst_n = 1'b0;
  always #1 clk = ~clk;

  // ---------------- DUT signals ----------------
  logic                  arvalid = 0, arready, rvalid, rready = 0, rlast, awvalid = 0, awready;
  logic                  wvalid = 0, wready, wlast = 0, bvalid, bready = 0;
  logic [ID_W-1:0]       arid = '0, rid, awid = '0, bid;
  logic [AXI_ADDR_W-1:0] araddr = '0, awaddr = '0;
  logic [7:0]            arlen = '0, awlen = '0;
  logic [2:0]            arsize = '0, awsize = '0;
  logic [1:0]            arburst = '0, awburst = '0, rresp, bresp;
  logic [AXI_DW-1:0]     rdata, wdata = '0;
  logic [AXI_DW/8-1:0]   wstrb = '0;
  logic                  psel = 0, penable = 0, pwrite = 0, pready, pslverr;
  logic [11:0]           paddr = '0;
  logic [31:0]           pwdata = '0, prdata;
  cmd_e                  dram_cmd;
  logic [BG_W-1:0]       dram_bg;
  logic [BANK_BITS-1:0]  dram_bank;
  logic [ROW_BITS-1:0]   dram_row;
  logic [COL_BITS-1:0]   dram_col;
  logic                  dram_wvalid, dram_rvalid, init_done, idle;
  logic [DATA_W-1:0]     dram_wdata, dram_rdata;
  logic [DATA_W/8-1:0]   dram_wmask;
  bank_state_e           bank_state [N_BANKS];

  mc_lite u_dut (
    .clk, .rst_n,
    .s_arvalid(arvalid), .s_arready(arready), .s_arid(arid), .s_araddr(araddr), .s_arlen(arlen),
    .s_arsize(arsize), .s_arburst(arburst), .s_rvalid(rvalid), .s_rready(rready), .s_rid(rid),
    .s_rdata(rdata), .s_rresp(rresp), .s_rlast(rlast),
    .s_awvalid(awvalid), .s_awready(awready), .s_awid(awid), .s_awaddr(awaddr), .s_awlen(awlen),
    .s_awsize(awsize), .s_awburst(awburst), .s_wvalid(wvalid), .s_wready(wready), .s_wdata(wdata),
    .s_wstrb(wstrb), .s_wlast(wlast), .s_bvalid(bvalid), .s_bready(bready), .s_bid(bid), .s_bresp(bresp),
    .psel, .penable, .pwrite, .paddr, .pwdata, .prdata, .pready, .pslverr,
    .dram_cmd, .dram_bg, .dram_bank, .dram_row, .dram_col, .dram_wvalid, .dram_wdata, .dram_wmask,
    .dram_rvalid, .dram_rdata, .init_done, .idle, .bank_state);

  timing_t tim_live;
  assign tim_live = u_dut.tim;
  dram_model u_model (.clk, .rst_n, .tim(tim_live), .cmd(dram_cmd), .bg(dram_bg), .bank(dram_bank),
                      .row(dram_row), .col(dram_col), .wvalid(dram_wvalid), .wdata(dram_wdata),
                      .wmask(dram_wmask), .rvalid(dram_rvalid), .rdata(dram_rdata));

  // ---------------- bookkeeping ----------------
  int     errors = 0, seed = 1, n_ops = 2000, err_pct = 2;
  longint cyc = 0;
  string  test = "random", inject = "";
  int     trefi;
  int     n_rd_ok = 0, n_rd_err = 0, n_wr_ok = 0, n_wr_err = 0, n_rsp = 0, n_b = 0;
  int     n_drain = 0, n_ref_bus = 0;
  bit     trace = 0;
  bit     drain_q = 0;

  function automatic void fail(input string msg);
    errors++;
    if (errors <= 20) $display("TB ERROR @%0d: %s", cyc, msg);
  endfunction

  logic [BURST_W-1:0] ref_mem [logic [ADDR_BITS-1:0]];
  bit                 pend_w  [logic [ADDR_BITS-1:0]];     // a write to this address has no B yet
  function automatic logic [BURST_W-1:0] ref_rd(input logic [ADDR_BITS-1:0] a);
    return ref_mem.exists(a) ? ref_mem[a] : {BURST_W{1'b1}};   // the model returns all-ones if unwritten
  endfunction

  typedef struct { logic [BURST_W-1:0] data; bit err; logic [7:0] len; longint t0; logic [ADDR_BITS-1:0] a; } rexp_t;
  typedef struct { bit err; logic [ADDR_BITS-1:0] a; logic [BURST_W-1:0] d; logic [BURST_BYTES-1:0] m; } bexp_t;
  rexp_t rexp [16][$];
  bexp_t bexp [16][$];
  int    rd_open = 0;
  longint last_lat [16];

  // ---------------- APB ----------------
  bit apb_idle_at;                                       // `idle` at the last ACCESS edge
  function automatic logic [7:0] bad_len();
    int l;
    l = $urandom_range(0, 15);
    return 8'((l == RD_LEN) ? RD_LEN + 1 : l);
  endfunction
  task automatic apb(input bit wr_n, input logic [11:0] a, input logic [31:0] d, output logic [31:0] q,
                     output bit err);
    @(negedge clk); psel = 1; penable = 0; pwrite = wr_n; paddr = a; pwdata = d;
    @(negedge clk); penable = 1;
    @(posedge clk); q = prdata; err = pslverr; apb_idle_at = idle;   // PREADY is always 1: one ACCESS cycle
    @(negedge clk); psel = 0; penable = 0;
  endtask
  task automatic apb_wr(input logic [11:0] a, input logic [31:0] d, input bit exp_err, input string what);
    logic [31:0] q; bit e;
    apb(1'b1, a, d, q, e);
    if (e !== exp_err) fail($sformatf("APB write %s (0x%03h): PSLVERR %0b, expected %0b", what, a, e, exp_err));
  endtask
  task automatic apb_rd(input logic [11:0] a, output logic [31:0] q, input bit exp_err = 1'b0);
    bit e;
    apb(1'b0, a, 32'h0, q, e);
    if (e !== exp_err) fail($sformatf("APB read 0x%03h: PSLVERR %0b, expected %0b", a, e, exp_err));
  endtask

  // ---------------- AXI master ----------------
  function automatic logic [ADDR_BITS-1:0] mk_addr(input int r, input int b, input int c);
    logic [ADDR_BITS-1:0] a;
    a = ADDR_BITS'(r);
    a = (a << BANK_IDX_BITS) | ADDR_BITS'(b);
    a = (a << COL_BITS) | ADDR_BITS'(c);
    return a << OFFSET_BITS;
  endfunction

  // kind: 0 ok, 1 bad length, 2 misaligned, 3 out of range, 4 bad size
  task automatic axi_read(input logic [ID_W-1:0] id, input logic [ADDR_BITS-1:0] a, input int kind = 0);
    rexp_t x;
    while (kind == 0 && pend_w.exists(a)) @(negedge clk);
    @(negedge clk);
    arvalid = 1; arid = id; arburst = 2'b01; arsize = 3'd3; arlen = 8'(RD_LEN);
    araddr  = AXI_ADDR_W'(a);
    case (kind)
      1: arlen  = bad_len();
      2: araddr = AXI_ADDR_W'(a) | AXI_ADDR_W'(8);
      3: araddr = AXI_ADDR_W'(a) | (AXI_ADDR_W'(1) << ADDR_BITS);
      4: arsize = 3'd2;
      default: ;
    endcase
    do @(posedge clk); while (!arready);
    x = '{data: ref_rd(a), err: (kind != 0), len: arlen, t0: cyc, a: a};
    rexp[id].push_back(x);
    rd_open++;
    if (kind == 0) n_rd_ok++; else n_rd_err++;
    arvalid <= 1'b0;
  endtask

  task automatic axi_write(input logic [ID_W-1:0] id, input logic [ADDR_BITS-1:0] a,
                           input logic [BURST_W-1:0] d, input logic [BURST_BYTES-1:0] m, input int kind = 0);
    int nb;
    while (pend_w.exists(a)) @(negedge clk);
    @(negedge clk);
    awvalid = 1; awid = id; awburst = 2'b01; awsize = 3'd3; awlen = 8'(RD_LEN); awaddr = AXI_ADDR_W'(a);
    case (kind)
      1: awlen  = bad_len();
      2: awaddr = AXI_ADDR_W'(a) | AXI_ADDR_W'(8);
      3: awaddr = AXI_ADDR_W'(a) | (AXI_ADDR_W'(1) << ADDR_BITS);
      4: awsize = 3'd2;
      default: ;
    endcase
    nb = int'(awlen) + 1;
    do @(posedge clk); while (!awready);
    bexp[id].push_back('{err: (kind != 0), a: a, d: d, m: m});
    if (kind == 0) pend_w[a] = 1'b1;
    awvalid <= 1'b0;
    for (int k = 0; k < nb; k++) begin
      @(negedge clk);
      wvalid = 1; wlast = (k == nb - 1);
      wdata  = (k < AXI_BEATS) ? d[k * AXI_DW +: AXI_DW] : AXI_DW'(64'hDEAD_BEEF);
      wstrb  = (k < AXI_BEATS) ? m[k * (AXI_DW / 8) +: AXI_DW / 8] : '1;
      do @(posedge clk); while (!wready);
      wvalid <= 1'b0;
    end
    if (kind == 0) n_wr_ok++; else n_wr_err++;
  endtask

  // ---------------- R / B collectors ----------------
  int                 rbeats [16];
  logic [BURST_W-1:0] racc   [16];
  bit                 rbad   [16];
  int                 rr_pct = 85, br_pct = 85;
  always @(negedge clk) begin
    rready = ($urandom_range(0, 99) < rr_pct);
    bready = ($urandom_range(0, 99) < br_pct);
  end

  always @(posedge clk) begin
    cyc++;
    if (rst_n && rvalid && rready) begin
      int i;
      i = int'(rid);
      if (rexp[i].size() == 0) fail($sformatf("R beat for ID %0d with no read outstanding", i));
      else begin
        if (rbeats[i] < AXI_BEATS) racc[i][rbeats[i] * AXI_DW +: AXI_DW] = rdata;
        if (rexp[i][0].err ? (rresp !== 2'b10 || rdata !== '0) : (rresp !== 2'b00)) rbad[i] = 1'b1;
        rbeats[i]++;
        if (rlast) begin
          rexp_t x;
          x = rexp[i].pop_front();
          if (rbeats[i] != int'(x.len) + 1)
            fail($sformatf("read ID %0d addr %h: %0d beats, expected %0d", i, x.a, rbeats[i], int'(x.len) + 1));
          else if (rbad[i]) fail($sformatf("read ID %0d addr %h: bad RRESP or error data (err %0b)", i, x.a, x.err));
          else if (!x.err && racc[i] !== x.data)
            fail($sformatf("read ID %0d addr %h: data %h..., expected %h...", i, x.a, racc[i][63:0], x.data[63:0]));
          last_lat[i] = cyc - x.t0;
          rbeats[i] = 0; rbad[i] = 1'b0;
          rd_open--; n_rsp++;
        end
      end
    end
    if (rst_n && bvalid && bready) begin
      int i;
      i = int'(bid);
      if (bexp[i].size() == 0) fail($sformatf("B for ID %0d with no write outstanding", i));
      else begin
        bexp_t x;
        x = bexp[i].pop_front();
        if (bresp !== (x.err ? 2'b10 : 2'b00)) fail($sformatf("B ID %0d addr %h: BRESP %b, err %0b", i, x.a, bresp, x.err));
        if (!x.err) begin
          logic [BURST_W-1:0] cur;
          cur = ref_rd(x.a);
          for (int k = 0; k < BURST_BYTES; k++) if (x.m[k]) cur[k * 8 +: 8] = x.d[k * 8 +: 8];
          ref_mem[x.a] = cur;
          pend_w.delete(x.a);
        end
        n_b++;
      end
    end
    if (rst_n && trace && dram_cmd != CMD_NOP && (dram_cmd != CMD_RD || dram_row != 0))
      $display("TRACE @%0d %s bg%0d b%0d row %0d col %0d | oldest wait %0d hol %0b", cyc, dram_cmd.name(), dram_bg,
               dram_bank, dram_row, dram_col, u_dut.u_core.u_sched.e_wait[u_dut.u_core.u_sched.oldest],
               u_dut.u_core.u_sched.hol_mode);
    if (rst_n) begin
      if (u_dut.u_core.drain_mode && !drain_q) n_drain++;
      drain_q = u_dut.u_core.drain_mode;
      if (dram_cmd inside {CMD_REF, CMD_REFPB}) n_ref_bus++;
    end
  end

  function automatic int outstanding();
    int n;
    n = 0;
    for (int i = 0; i < 16; i++) n += rexp[i].size() + bexp[i].size();
    return n;
  endfunction

  task automatic wait_quiet(input int limit = 400000);
    fork
      begin wait (outstanding() == 0); wait (idle); end
      begin repeat (limit) @(posedge clk); fail("timeout waiting for outstanding transactions"); end
    join_any
    disable fork;
  endtask

  // ---------------- tests ----------------
  ctrl_t cfg;
  int    cap = 256, wmlo = 4, wmhi = 12;

  task automatic configure();
    logic [31:0] q;
    cfg = CTRL_DEF;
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
    apb_wr(12'h008, 32'({cfg.refpb_en, cfg.ref_postpone_en, cfg.starve_en, cfg.addr_map, cfg.page_policy,
                        cfg.sched_mode}), 1'b0, "CTRL");
    apb_wr(12'h00C, 32'(cap), 1'b0, "STARVE_CAP");
    apb_wr(12'h014, 32'({wmhi[4:0], 3'b0, wmlo[4:0]}), 1'b0, "WBUF_WM");
    if ($value$plusargs("TREFI=%d", trefi))   apb_wr(12'h08C, 32'(trefi), 1'b0, "T_TREFI");
    if ($value$plusargs("TREFIPB=%d", trefi)) apb_wr(12'h094, 32'(trefi), 1'b0, "T_TREFIPB");
    apb_rd(12'h008, q);
    if (q[6:0] !== 7'({cfg.refpb_en && (REFPB_EN != 0), cfg.ref_postpone_en, cfg.starve_en, cfg.addr_map,
                       cfg.page_policy, cfg.sched_mode}))
      fail($sformatf("CTRL reads back %h", q));
    $display("TB: profile %0d, test %s, seed %0d, sched %0d page %0d map %0d postpone %0d refpb %0d starve %0d cap %0d wm %0d/%0d",
             PROFILE_ID, test, seed, cfg.sched_mode, cfg.page_policy, cfg.addr_map, cfg.ref_postpone_en,
             cfg.refpb_en, cfg.starve_en, cap, wmlo, wmhi);
  endtask

  task automatic reg_checks_idle();
    logic [31:0] q, v;
    apb_rd(12'h000, q);
    if (q[7:0] !== 8'(PROFILE_ID) || q[15:8] !== 8'(N_BANKS)) fail($sformatf("ID reads %h", q));
    apb_rd(12'h0FC, q, 1'b1);                                   // unmapped
    apb_rd(12'h009, q, 1'b1);                                   // unaligned
    apb_wr(12'h004, 32'h0, 1'b1, "STATUS (read-only)");
    apb_wr(12'h100, 32'h0, 1'b1, "RD_COUNT (read-only)");
    apb_wr(12'h014, 32'h0000_0404, 1'b1, "WBUF_WM lo >= hi");
    apb_wr(12'h014, 32'h0000_1100, 1'b1, "WBUF_WM hi > QDEPTH");
    apb_wr(12'h008, 32'h0000_0006, 1'b1, "CTRL page_policy 3");
    // a timing register while idle: write, read back, restore
    apb_rd(12'h080, v);                                         // T_TRTP
    apb_wr(12'h080, v + 1, 1'b0, "T_TRTP while idle");
    apb_rd(12'h080, q);
    if (q !== v + 1) fail($sformatf("T_TRTP reads %0d after writing %0d", q, v + 1));
    apb_wr(12'h080, v, 1'b0, "T_TRTP restore");
  endtask

  task automatic test_random();
    bit busy_checked = 1'b0;
    fork
      // the traffic
      begin
        for (int i = 0; i < n_ops; i++) begin
          logic [ADDR_BITS-1:0] a;
          logic [ID_W-1:0]      id;
          int                   kind;
          a    = mk_addr($urandom_range(0, 3), $urandom_range(0, N_BANKS - 1), $urandom_range(0, 7));
          id   = ID_W'($urandom_range(0, 15));
          kind = ($urandom_range(0, 99) < err_pct) ? $urandom_range(1, 4) : 0;
          while (rd_open > 24) @(negedge clk);
          if ($urandom_range(0, 99) < 55) axi_read(id, a, kind);
          else begin
            logic [BURST_W-1:0] d;
            for (int k = 0; k < BURST_W / 32; k++) d[k * 32 +: 32] = $urandom;
            axi_write(id, a, d, ($urandom_range(0, 3) == 0) ? BURST_BYTES'({$urandom, $urandom}) : '1, kind);
          end
          // a read right after a write to the same address now and then: RAW forwarding
          if ($urandom_range(0, 9) == 0) axi_read(ID_W'($urandom_range(0, 15)), a);
        end
      end
      // one timing-register write while busy: PSLVERR, value unchanged
      begin
        logic [31:0] v, q;
        bit e;
        wait (outstanding() > 8 && !idle);
        apb_rd(12'h040, v);
        apb(1'b1, 12'h040, v + 1, q, e);
        if (e !== !apb_idle_at) fail($sformatf("T_CL write with idle=%0b: PSLVERR %0b", apb_idle_at, e));
        apb_rd(12'h040, q);
        if (!apb_idle_at && q !== v) fail($sformatf("T_CL changed while busy: %0d -> %0d", v, q));
        if (apb_idle_at) apb_wr(12'h040, v, 1'b0, "T_CL restore");
        busy_checked = !apb_idle_at;
        if (!busy_checked) $display("TB: note: the controller went idle during the busy-write check");
      end
    join
    wait_quiet();
    if (!busy_checked) $display("TB: note: busy-write check found the controller idle");
  endtask

  task automatic test_starve();
    longint t_victim;
    int     n_hits = 400;
    logic [ADDR_BITS-1:0] victim;
    victim = mk_addr(1, 0, 0);
    // open row 0 of bank 0 and fill the queue with row hits, then add the victim behind them
    for (int i = 0; i < 8; i++) axi_read(ID_W'(1 + i % 15), mk_addr(0, 0, i % 8));
    axi_read(ID_W'(0), victim);
    t_victim = cyc;
    if (trace) $display("TRACE @%0d victim accepted", cyc);
    for (int i = 0; i < n_hits; i++) begin
      while (rd_open > 20) @(negedge clk);
      axi_read(ID_W'(1 + i % 15), mk_addr(0, 0, i % 8));
    end
    wait_quiet();
    $display("TB: starve test: victim latency %0d cycles (cap %0d, cap %s), stream of %0d hits ended at +%0d",
             last_lat[0], cap, cfg.starve_en ? "on" : "off", n_hits, cyc - t_victim);
    if (cfg.starve_en && last_lat[0] > cap + 200) fail($sformatf("victim waited %0d cycles with the cap on", last_lat[0]));
    if (!cfg.starve_en && last_lat[0] < (cyc - t_victim) / 2)
      fail($sformatf("victim served after %0d cycles with the cap off: the stream did not starve it", last_lat[0]));
  endtask

  // ---------------- end-of-run checks ----------------
  task automatic final_checks();
    logic [31:0] q, c [11];
    int          ref_lo, ref_hi;
    apb_rd(12'h004, q);
    if (q[19:17] !== 3'b0) fail($sformatf("STATUS error bits %b (orphan, late, overflow)", q[19:17]));
    for (int i = 0; i < 11; i++) begin
      if (i == 5) ref_lo = n_ref_bus;
      apb_rd(12'(12'h100 + 4 * i), c[i]);
      if (i == 5) ref_hi = n_ref_bus;
    end
    if (c[0] != 32'(n_rd_ok)) fail($sformatf("RD_COUNT %0d, bench sent %0d", c[0], n_rd_ok));
    if (c[1] != 32'(n_wr_ok)) fail($sformatf("WR_COUNT %0d, bench sent %0d", c[1], n_wr_ok));
    if (c[2] + c[3] + c[4] != c[0] - c[10] + c[1])
      fail($sformatf("HIT %0d + MISS %0d + CONFLICT %0d != reads %0d - forwarded %0d + writes %0d",
                     c[2], c[3], c[4], c[0], c[10], c[1]));
    // a refresh can issue while the counters are read: the counter counts it a cycle before the bus shows it
    if (int'(c[5]) < ref_lo || int'(c[5]) > ref_hi + 1)
      fail($sformatf("REF_COUNT %0d, bus showed %0d..%0d", c[5], ref_lo, ref_hi));
    if (u_model.n_viol != 0) fail($sformatf("DRAM model saw %0d violations", u_model.n_viol));
    if (u_dut.u_core.u_tchk.n_fail_total != 0)
      fail($sformatf("command-bus SVA: %0d failures", u_dut.u_core.u_tchk.n_fail_total));
    if (u_dut.u_core.u_cchk.n_fail_total != 0)
      fail($sformatf("controller SVA: %0d failures", u_dut.u_core.u_cchk.n_fail_total));
    $display("TB: reads %0d (+%0d unsupported), writes %0d (+%0d unsupported); hit %0d miss %0d conflict %0d; ref %0d postponed %0d; fwd %0d starve %0d; drain entered %0d; mean read latency %0.1f",
             n_rd_ok, n_rd_err, n_wr_ok, n_wr_err, c[2], c[3], c[4], c[5], c[6], c[10], c[9], n_drain,
             (n_rd_ok + n_rd_err) ? real'({c[8], c[7]}) / real'(n_rd_ok + n_rd_err) : 0.0);
  endtask

  initial begin
    void'($value$plusargs("SEED=%d", seed));
    void'($value$plusargs("N=%d", n_ops));
    void'($value$plusargs("ERR=%d", err_pct));
    void'($value$plusargs("TEST=%s", test));
    trace = $test$plusargs("TRACE");
    process::self().srandom(seed);
    if (test == "starve") begin rr_pct = 100; br_pct = 100; end
    repeat (5) @(posedge clk);
    rst_n = 1'b1;
    wait (init_done);
    reg_checks_idle();
    configure();
    if ($value$plusargs("INJECT=%s", inject)) begin
      $display("TB: fault injected for %s", inject);
      case (inject)
        "C01":   force u_dut.u_core.ref_urgent = 1'b0;
        "C02":   force u_dut.u_core.u_sched.starving = 1'b0;
        "C05":   force u_dut.u_core.u_sched.id_blk = '0;
        default: fail($sformatf("unknown +INJECT=%s", inject));
      endcase
    end
    case (test)
      "random": test_random();
      "starve": test_starve();
      default:  fail($sformatf("unknown test %s", test));
    endcase
    final_checks();
    if (errors == 0) $display("TB_RESULT: PASS");
    else             $display("TB_RESULT: FAIL (%0d errors)", errors);
    $finish;
  end

  initial begin
    #(2 * 3_000_000);
    $display("TB ERROR: global timeout");
    $display("TB_RESULT: FAIL (timeout)");
    $finish;
  end
endmodule
