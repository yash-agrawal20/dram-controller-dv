// tb_basic: Stage 2 directed bench for mc_core (no UVM; the UVM environment is Stage 6).
//
// Plusargs: +N=<ops> +SEED=<n> (scripts/run_basic.sh turns it into +verilator+seed+<n>) +CLOSED (closed page)
//           +ADAPT (adaptive page) +XOR (BG-XOR map) +NOPOSTPONE +REFPB +FCFS (default since Stage 4: FR-FCFS)
//           +DEBTTRACE (print every change of the refresh debt)
// Checks:
//   - a write then a read of the same address returns the written data (the Stage 2 gate);
//   - N random reads/writes over 4 rows x all banks x 8 columns return reference data, in request
//     order: total order under FCFS (strictly oldest-first), per-ID order under FR-FCFS (P5);
//   - every read gets its response; the stub sees no CAS to a closed bank or ACT to an open bank;
//   - refresh: REF (or REFpb) commands appear while idle, and the debt never exceeds 8;
//   - the controller's own error flags (refresh overflow, late write data, orphan read data) stay 0.
// Timing rules are NOT checked here: that is the Stage 3 DRAM model and the Stage 5 checker.
`timescale 1ns/1ps
module tb_basic;
  import mc_cfg_pkg::*;
  import mc_pkg::*;

  logic clk = 1'b0, rst_n = 1'b0;
  always #1 clk = ~clk;

  timing_t tim;
  ctrl_t   ctrl;
  pol_t    pol = POL_DEF;
  logic                   rd_req_err = 1'b0, rsp_err, drain_mode;
  logic [7:0]             rd_req_len = 8'(RD_LEN), rsp_len;
  logic [QIDX_W:0]        rq_count, wq_count;
  ev_t                    ev;
  logic                   rd_req_valid = 0, rd_req_ready, wr_req_valid = 0, wr_req_ready;
  logic [ID_W-1:0]        rd_req_id = '0, wr_req_id = '0;
  logic [ADDR_BITS-1:0]   rd_req_addr = '0, wr_req_addr = '0;
  logic [BURST_W-1:0]     wr_req_data = '0;
  logic [BURST_BYTES-1:0] wr_req_mask = '0;
  logic                   rsp_valid, rsp_ready;
  logic [ID_W-1:0]        rsp_id;
  logic [BURST_W-1:0]     rsp_data;
  cmd_e                   dram_cmd;
  logic [BG_W-1:0]        dram_bg;
  logic [BANK_BITS-1:0]   dram_bank;
  logic [ROW_BITS-1:0]    dram_row;
  logic [COL_BITS-1:0]    dram_col;
  logic                   dram_wvalid, dram_rvalid;
  logic [DATA_W-1:0]      dram_wdata, dram_rdata;
  logic [DATA_W/8-1:0]    dram_wmask;
  logic                   init_done, idle, err_ref_overflow, err_wr_late, err_rd_orphan;
  logic [DEBT_W-1:0]      ref_debt;
  bank_state_e            bank_state [N_BANKS];

  mc_core dut (.*);
`ifdef MC_USE_MODEL
  dram_model stub (.clk,
`else
  dram_stub stub (.clk,
`endif .rst_n, .tim, .cmd(dram_cmd), .bg(dram_bg), .bank(dram_bank),
                  .row(dram_row), .col(dram_col), .wvalid(dram_wvalid), .wdata(dram_wdata),
                  .wmask(dram_wmask), .rvalid(dram_rvalid), .rdata(dram_rdata));

  // ---------------- reference model and scoreboard ----------------
  logic [BURST_W-1:0] ref_mem [logic [ADDR_BITS-1:0]];
  typedef struct { logic [ID_W-1:0] id; logic [BURST_W-1:0] data; logic [ADDR_BITS-1:0] addr; } exp_t;
  exp_t   exp_q [$];
  int     n_rd = 0, n_wr = 0, n_rsp = 0, errors = 0, max_debt = 0, n_ref = 0, n_refpb = 0;
  int     seed = 1, n_ops = 400;
  bit     debt_trace = 0;
  logic [DEBT_W-1:0] debt_q = '0;
  longint cyc = 0;

  function automatic logic [BURST_W-1:0] rd_ref(input logic [ADDR_BITS-1:0] a);
    return ref_mem.exists(a) ? ref_mem[a] : {BURST_W{1'b1}};   // stub returns all-ones if unwritten
  endfunction

  function automatic logic [ADDR_BITS-1:0] mk_addr(input int r, input int b, input int c);
    logic [ADDR_BITS-1:0] a;
    a = ADDR_BITS'(r);
    a = (a << BANK_IDX_BITS) | ADDR_BITS'(b);
    a = (a << COL_BITS) | ADDR_BITS'(c);
    return a << OFFSET_BITS;
  endfunction

  task automatic do_write(input logic [ADDR_BITS-1:0] a, input logic [BURST_W-1:0] d,
                          input logic [BURST_BYTES-1:0] m, input logic [ID_W-1:0] id);
    logic [BURST_W-1:0] cur;
    @(negedge clk);
    wr_req_valid = 1; wr_req_addr = a; wr_req_data = d; wr_req_mask = m; wr_req_id = id;
    do @(posedge clk); while (!wr_req_ready);
    // posted write: the reference changes at acceptance (FCFS keeps later reads behind it)
    cur = rd_ref(a);
    for (int k = 0; k < BURST_BYTES; k++) if (m[k]) cur[k * 8 +: 8] = d[k * 8 +: 8];
    ref_mem[a] = cur;
    n_wr++;
    @(negedge clk); wr_req_valid = 0;
  endtask

  task automatic do_read(input logic [ADDR_BITS-1:0] a, input logic [ID_W-1:0] id);
    @(negedge clk);
    rd_req_valid = 1; rd_req_addr = a; rd_req_id = id;
    do @(posedge clk); while (!rd_req_ready);
    exp_q.push_back('{id: id, data: rd_ref(a), addr: a});
    n_rd++;
    @(negedge clk); rd_req_valid = 0;
  endtask

  // responses, random back-pressure
  always @(negedge clk) rsp_ready = ($urandom_range(0, 9) < 8);
  always @(posedge clk) begin
    exp_t e;                       // declared without an initializer: a static initializer runs once
    cyc++;
    if (rst_n && rsp_valid && rsp_ready) begin
      if (exp_q.size() == 0) begin
        errors++; $display("TB ERROR @%0d: response with nothing expected", cyc);
      end else begin
        int k;
        k = 0;                     // FCFS: the oldest; FR-FCFS: the oldest of this ID
        if (ctrl.sched_mode) while (k < exp_q.size() - 1 && exp_q[k].id != rsp_id) k++;
        e = exp_q[k];
        exp_q.delete(k);
        if (rsp_id !== e.id || rsp_data !== e.data) begin
          errors++;
          $display("TB ERROR @%0d: read %h id %0d: got id %0d data %h, expected %h",
                   cyc, e.addr, e.id, rsp_id, rsp_data[63:0], e.data[63:0]);
        end
      end
      n_rsp++;
    end
    if (rst_n && debt_trace && ref_debt != debt_q)
      $display("DEBT @%0d %0d -> %0d | pb_bank %0d wanted %0b open %0b rq %0d wq %0d urgent %0b ok_refpb %0b",
               cyc, debt_q, ref_debt, dut.pb_bank, dut.u_sched.bank_wanted[dut.pb_bank],
               dut.bank_open[dut.pb_bank], rq_count, wq_count, dut.ref_urgent, dut.ok_refpb[dut.pb_bank]);
    debt_q = ref_debt;
    if (rst_n) begin
      if (int'(ref_debt) > max_debt) max_debt = int'(ref_debt);
      if (dram_cmd == CMD_REF)   n_ref++;
      if (dram_cmd == CMD_REFPB) n_refpb++;
    end
  end

  initial begin
    void'($value$plusargs("SEED=%d", seed));
    void'($value$plusargs("N=%d", n_ops));
    process::self().srandom(seed);   // the stimulus stream depends on +SEED
    debt_trace = $test$plusargs("DEBTTRACE");
    tim  = TIMING_DEF;
    ctrl = CTRL_DEF;
    if ($test$plusargs("CLOSED"))     ctrl.page_policy = 2'd1;
    if ($test$plusargs("ADAPT"))      ctrl.page_policy = 2'd2;
    if ($test$plusargs("FCFS"))       ctrl.sched_mode = 1'b0;
    if ($test$plusargs("XOR"))        ctrl.addr_map = 1'b1;
    if ($test$plusargs("NOPOSTPONE")) ctrl.ref_postpone_en = 1'b0;
    if ($test$plusargs("REFPB"))      ctrl.refpb_en = 1'b1;
    $display("TB: profile %0d, %0d ops, seed %0d, sched %0d, page %0d, map %0d, postpone %0d, refpb %0d",
             PROFILE_ID, n_ops, seed, ctrl.sched_mode, ctrl.page_policy, ctrl.addr_map, ctrl.ref_postpone_en,
             ctrl.refpb_en);
    repeat (5) @(posedge clk);
    rst_n = 1'b1;
    wait (init_done);
    $display("TB: init done at cycle %0d", cyc);

    // 1. Stage 2 gate: write then read one address in bank 0
    do_write(mk_addr(0, 0, 0), {BURST_BYTES{8'hA5}} ^ BURST_W'(64'h0123_4567_89AB_CDEF), '1, 4'd3);
    do_read (mk_addr(0, 0, 0), 4'd3);

    // 2. random traffic: 4 rows x all banks x 8 columns -> hits, misses and conflicts
    for (int i = 0; i < n_ops; i++) begin
      logic [ADDR_BITS-1:0] a;
      a = mk_addr($urandom_range(0, 3), $urandom_range(0, N_BANKS - 1), $urandom_range(0, 7));
      if ($urandom_range(0, 1)) begin
        logic [BURST_W-1:0] d;
        for (int k = 0; k < BURST_W / 32; k++) d[k * 32 +: 32] = $urandom;
        do_write(a, d, ($urandom_range(0, 3) == 0) ? BURST_BYTES'({$urandom, $urandom}) : '1,
                 ID_W'($urandom_range(0, 15)));
      end else
        do_read(a, ID_W'($urandom_range(0, 15)));
    end

    // 3. drain, then idle for 3 refresh intervals
    fork
      begin wait (exp_q.size() == 0 && idle); end
      begin repeat (200000) @(posedge clk); errors++; $display("TB ERROR: drain timeout"); end
    join_any
    disable fork;
    $display("TB: traffic done at cycle %0d", cyc);
    begin
      int idle_cyc;
      idle_cyc = 3 * int'(ctrl.refpb_en && REFPB_EN != 0 ? tim.trefipb * N_BANKS : tim.trefi) + 100;
      repeat (idle_cyc) @(posedge clk);
    end

    // ---------------- checks ----------------
    if (n_rsp != n_rd)            begin errors++; $display("TB ERROR: %0d reads, %0d responses", n_rd, n_rsp); end
`ifdef MC_USE_MODEL
    if (stub.n_viol != 0)         begin errors++; $display("TB ERROR: DRAM model saw %0d violations", stub.n_viol); end
`else
    if (stub.errors != 0)         begin errors++; $display("TB ERROR: stub saw %0d protocol errors", stub.errors); end
`endif
    if (err_ref_overflow || err_wr_late || err_rd_orphan) begin errors++; $display("TB ERROR: controller error flags ovf=%0b late=%0b orphan=%0b", err_ref_overflow, err_wr_late, err_rd_orphan); end
    if (max_debt > REF_POSTPONE_MAX) begin errors++; $display("TB ERROR: refresh debt reached %0d", max_debt); end
    if (n_ref + n_refpb < 3)      begin errors++; $display("TB ERROR: only %0d refreshes", n_ref + n_refpb); end
    if (dut.u_tchk.n_fail_total != 0) begin errors++; $display("TB ERROR: command-bus SVA: %0d failures", dut.u_tchk.n_fail_total); end
    if (dut.u_cchk.n_fail_total != 0) begin errors++; $display("TB ERROR: controller SVA: %0d failures", dut.u_cchk.n_fail_total); end
    $display("TB: %0d writes, %0d reads, %0d responses; ACT %0d RD %0d WR %0d RDA %0d WRA %0d PRE %0d PREA %0d REF %0d REFpb %0d MRS %0d; max debt %0d; cycles %0d",
             n_wr, n_rd, n_rsp, stub.n_cmd[CMD_ACT], stub.n_cmd[CMD_RD], stub.n_cmd[CMD_WR],
             stub.n_cmd[CMD_RDA], stub.n_cmd[CMD_WRA], stub.n_cmd[CMD_PRE], stub.n_cmd[CMD_PREA],
             n_ref, n_refpb, stub.n_cmd[CMD_MRS], max_debt, cyc);
    if (errors == 0) $display("TB_RESULT: PASS");
    else             $display("TB_RESULT: FAIL (%0d errors)", errors);
    $finish;
  end
endmodule
