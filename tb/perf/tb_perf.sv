// tb_perf: Stage 9 trace-replay bench for mc_lite, with the checking DRAM model behind it (no SVA binds:
// the model checks every timing rule, and the Stage 9 cap variant breaks C02 by design).
//
// Trace file (+TRACEFILE=<path>, from perf/gen_traces.py): one request per line, "R|W <hex byte address> <id>".
// Requests are issued in trace order, one per cycle at most, each as soon as its address channel accepts it
// (closed loop: the controller's back-pressure sets the rate). +GAP=<n> spaces issues by at least n cycles
// (light load). W beats come from a separate process in AW order, so a write does not hold up the address
// stream. R and B are always ready. No data is checked here (Stages 4 and 6 do that).
//
// Configuration plusargs as in tb_lite: +FCFS +CLOSED +ADAPT +XOR +NOPOSTPONE +REFPB +NOSTARVE +CAP=<n>
//   +WMLO=<n> +WMHI=<n>.
// Outputs: +LATFILE=<path> one read latency per line (AR handshake to RLAST, cycles, in completion order);
//   +CMDFILE=<path> every DRAM command after init: "R|W <flat bank> <row> <col> <cycle>" for CAS, else
//   "<CMD> <flat bank> <row> 0 <cycle>" (mapping check, wasted-activation count);
//   one "PERF ..." summary line with key=value pairs.
`timescale 1ns/1ps
module tb_perf;
  import mc_cfg_pkg::*;
  import mc_pkg::*;

  logic clk = 1'b0, rst_n = 1'b0;
  always #1 clk = ~clk;

  logic                  arvalid = 0, arready, rvalid, rready = 1, rlast, awvalid = 0, awready;
  logic                  wvalid = 0, wready, wlast = 0, bvalid, bready = 1;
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

  // ---------------- trace ----------------
  bit                   t_wr [$];
  logic [ADDR_BITS-1:0] t_addr [$];
  int                   t_id [$];
  string                tracefile = "", latfile = "", cmdfile = "";
  int                   gap = 0, errors = 0, fd_lat = 0, fd_cmd = 0;

  function automatic void fail(input string msg);
    errors++;
    if (errors <= 20) $display("TB ERROR: %s", msg);
  endfunction

  task automatic load_trace();
    int fd, n;
    string op;
    logic [63:0] a;
    int id;
    fd = $fopen(tracefile, "r");
    if (fd == 0) begin fail($sformatf("cannot open trace %s", tracefile)); return; end
    while (!$feof(fd)) begin
      n = $fscanf(fd, "%s %h %d\n", op, a, id);
      if (n != 3) break;
      t_wr.push_back(op == "W");
      t_addr.push_back(ADDR_BITS'(a));
      t_id.push_back(id);
    end
    $fclose(fd);
  endtask

  // ---------------- APB ----------------
  task automatic apb(input bit wr_n, input logic [11:0] a, input logic [31:0] d, output logic [31:0] q);
    @(negedge clk); psel = 1; penable = 0; pwrite = wr_n; paddr = a; pwdata = d;
    @(negedge clk); penable = 1;
    @(posedge clk); q = prdata;
    if (pslverr) fail($sformatf("PSLVERR at APB 0x%03h", a));
    @(negedge clk); psel = 0; penable = 0;
  endtask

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
    apb(1'b1, 12'h008, 32'({cfg.refpb_en, cfg.ref_postpone_en, cfg.starve_en, cfg.addr_map, cfg.page_policy,
                            cfg.sched_mode}), q);
    apb(1'b1, 12'h00C, 32'(cap), q);
    apb(1'b1, 12'h014, 32'({wmhi[4:0], 3'b0, wmlo[4:0]}), q);
    apb(1'b1, 12'h018, 32'h1, q);                              // clear the counters (init MRS etc.)
  endtask

  // ---------------- traffic ----------------
  longint cyc = 0, t_first = -1, t_last = 0;
  longint ar_t0 [16][$];
  int     aw_q [$];                       // writes whose AW is accepted and whose W beats are still to go
  int     n_rd = 0, n_wr = 0, n_rsp = 0, n_b = 0, issued = 0;
  longint lat_sum = 0, lat_max = 0;
  int     lat [$];

  task automatic issue_all();
    for (int k = 0; k < t_wr.size(); k++) begin
      @(negedge clk);
      if (t_wr[k]) begin
        awvalid = 1; awid = ID_W'(t_id[k]); awburst = 2'b01; awsize = 3'($clog2(AXI_DATA_BYTES)); awlen = 8'(RD_LEN);
        awaddr  = AXI_ADDR_W'(t_addr[k]);
        do @(posedge clk); while (!awready);
        if (t_first < 0) t_first = cyc;
        aw_q.push_back(k);
        n_wr++;
        awvalid <= 1'b0;
      end else begin
        arvalid = 1; arid = ID_W'(t_id[k]); arburst = 2'b01; arsize = 3'($clog2(AXI_DATA_BYTES)); arlen = 8'(RD_LEN);
        araddr  = AXI_ADDR_W'(t_addr[k]);
        do @(posedge clk); while (!arready);
        if (t_first < 0) t_first = cyc;
        ar_t0[t_id[k]].push_back(cyc);
        n_rd++;
        arvalid <= 1'b0;
      end
      issued++;
      repeat (gap) @(posedge clk);
    end
  endtask

  // W beats, in AW order
  initial begin
    forever begin
      @(negedge clk);
      if (aw_q.size() != 0) begin
        int k;
        k = aw_q.pop_front();
        for (int b = 0; b < AXI_BEATS; b++) begin
          wvalid = 1; wlast = (b == AXI_BEATS - 1);
          wdata  = {AXI_DW / 32{32'(k)}};
          wstrb  = '1;
          do @(posedge clk); while (!wready);
          @(negedge clk);
          wvalid = 0; wlast = 0;
        end
      end
    end
  end

  // command counts on the DRAM bus
  int n_act = 0, n_pre = 0, n_prea = 0, n_ref = 0, n_rdc = 0, n_wrc = 0, n_drain = 0, rd_busy = 0, wr_busy = 0;
  bit drain_q = 0;

  always @(posedge clk) begin
    cyc++;
    if (rst_n && rvalid && rready && rlast) begin
      int i;
      longint l;
      i = int'(rid);
      if (ar_t0[i].size() == 0) fail($sformatf("R for ID %0d with no read outstanding", i));
      else begin
        l = cyc - ar_t0[i].pop_front();
        lat.push_back(int'(l));
        lat_sum += l;
        if (l > lat_max) lat_max = l;
        if (rresp != 2'b00) fail($sformatf("RRESP %b", rresp));
        n_rsp++;
        t_last = cyc;
      end
    end
    if (rst_n && bvalid && bready) begin
      if (bresp != 2'b00) fail($sformatf("BRESP %b", bresp));
      n_b++;
      t_last = cyc;
    end
    if (rst_n && init_done && t_first >= 0) begin
      case (dram_cmd)
        CMD_ACT:  n_act++;
        CMD_PRE:  n_pre++;
        CMD_PREA: n_prea++;
        CMD_REF, CMD_REFPB: n_ref++;
        default: ;
      endcase
      if (dram_cmd inside {CMD_RD, CMD_RDA}) n_rdc++;
      if (dram_cmd inside {CMD_WR, CMD_WRA}) n_wrc++;
      if (dram_rvalid) rd_busy++;
      if (dram_wvalid) wr_busy++;
      if (fd_cmd != 0 && dram_cmd inside {CMD_RD, CMD_RDA, CMD_WR, CMD_WRA})
        $fdisplay(fd_cmd, "%s %0d %0d %0d %0d", (dram_cmd inside {CMD_RD, CMD_RDA}) ? "R" : "W",
                  {dram_bg, dram_bank}, dram_row, dram_col, cyc);
      else if (fd_cmd != 0 && dram_cmd != CMD_NOP)
        $fdisplay(fd_cmd, "%s %0d %0d 0 %0d", dram_cmd.name().substr(4, dram_cmd.name().len() - 1), {dram_bg, dram_bank}, dram_row, cyc);
      if (u_dut.u_core.drain_mode && !drain_q) n_drain++;
      drain_q = u_dut.u_core.drain_mode;
    end
  end

  task automatic finish_run();
    logic [31:0] c [11];
    longint span;
    real    peak_bpc, bw_bpc;
    for (int i = 0; i < 11; i++) apb(1'b0, 12'(12'h100 + 4 * i), 32'h0, c[i]);
    if (u_model.n_viol != 0) fail($sformatf("DRAM model saw %0d violations", u_model.n_viol));
    if (c[0] != 32'(n_rd) || c[1] != 32'(n_wr)) fail($sformatf("counters %0d/%0d, bench %0d/%0d", c[0], c[1], n_rd, n_wr));
    span     = t_last - t_first + 1;
    peak_bpc = real'(BURST_BYTES) / real'(BURST_CLK);
    bw_bpc   = real'(n_rd + n_wr) * real'(BURST_BYTES) / real'(span);
    $display("PERF profile=%0d reads=%0d writes=%0d cycles=%0d hit=%0d miss=%0d conflict=%0d ref=%0d postponed=%0d starve=%0d fwd=%0d act=%0d pre=%0d prea=%0d rdcas=%0d wrcas=%0d drains=%0d rd_busy=%0d wr_busy=%0d lat_sum=%0d lat_max=%0d bytes_per_cycle=%0.4f peak_bytes_per_cycle=%0.4f bw_pct=%0.2f viol=%0d",
             PROFILE_ID, n_rd, n_wr, span, c[2], c[3], c[4], c[5], c[6], c[9], c[10], n_act, n_pre, n_prea,
             n_rdc, n_wrc, n_drain, rd_busy, wr_busy, lat_sum, lat_max, bw_bpc, peak_bpc,
             100.0 * bw_bpc / peak_bpc, u_model.n_viol);
  endtask

  initial begin
    void'($value$plusargs("TRACEFILE=%s", tracefile));
    void'($value$plusargs("LATFILE=%s", latfile));
    void'($value$plusargs("CMDFILE=%s", cmdfile));
    void'($value$plusargs("GAP=%d", gap));
    load_trace();
    if (t_wr.size() == 0) fail("empty trace");
    if (cmdfile != "") fd_cmd = $fopen(cmdfile, "w");
    repeat (5) @(posedge clk);
    rst_n = 1'b1;
    wait (init_done);
    configure();
    $display("TB: profile %0d, trace %s (%0d requests), gap %0d, sched %0d page %0d map %0d postpone %0d refpb %0d starve %0d cap %0d wm %0d/%0d",
             PROFILE_ID, tracefile, t_wr.size(), gap, cfg.sched_mode, cfg.page_policy, cfg.addr_map,
             cfg.ref_postpone_en, cfg.refpb_en, cfg.starve_en, cap, wmlo, wmhi);
    issue_all();
    wait (n_rsp == n_rd && n_b == n_wr);
    wait (idle);
    if (fd_cmd != 0) $fclose(fd_cmd);
    finish_run();
    if (latfile != "") begin
      fd_lat = $fopen(latfile, "w");
      foreach (lat[i]) $fdisplay(fd_lat, "%0d", lat[i]);
      $fclose(fd_lat);
    end
    if (errors == 0) $display("TB_RESULT: PASS");
    else             $display("TB_RESULT: FAIL (%0d errors)", errors);
    $finish;
  end

  initial begin
    #(2 * 40_000_000);
    $display("TB ERROR: global timeout");
    $display("TB_RESULT: FAIL (timeout)");
    $finish;
  end
endmodule
