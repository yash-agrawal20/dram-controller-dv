// tb_top: UVM testbench top for mc_lite (Stage 6).
// mc_lite with the checking DRAM model behind it and both assertion checkers bound into mc_core
// (tb/sva/mc_bind.sv). The probe interface is driven from hierarchical references for coverage and the
// end-of-test checks only; the scoreboards predict from the pins.
module tb_top;
  import uvm_pkg::*;
  import mc_cfg_pkg::*;
  import mc_pkg::*;
  import mc_tb_pkg::*;
  import mc_test_pkg::*;

  logic clk = 1'b0;
  always #(CLK_PERIOD / 2.0) clk = ~clk;

  mc_rst_if   rif (.clk(clk));
  initial rif.rst_n = 1'b0;
  wire rst_n = rif.rst_n;

  mc_axi_if   axi  (.clk(clk), .rst_n(rst_n));
  mc_apb_if   apb  (.clk(clk), .rst_n(rst_n));
  mc_dram_if  dram (.clk(clk), .rst_n(rst_n));
  mc_probe_if prb  (.clk(clk), .rst_n(rst_n));

  mc_lite u_dut (
    .clk, .rst_n,
    .s_arvalid(axi.arvalid), .s_arready(axi.arready), .s_arid(axi.arid), .s_araddr(axi.araddr),
    .s_arlen(axi.arlen), .s_arsize(axi.arsize), .s_arburst(axi.arburst),
    .s_rvalid(axi.rvalid), .s_rready(axi.rready), .s_rid(axi.rid), .s_rdata(axi.rdata), .s_rresp(axi.rresp),
    .s_rlast(axi.rlast),
    .s_awvalid(axi.awvalid), .s_awready(axi.awready), .s_awid(axi.awid), .s_awaddr(axi.awaddr),
    .s_awlen(axi.awlen), .s_awsize(axi.awsize), .s_awburst(axi.awburst),
    .s_wvalid(axi.wvalid), .s_wready(axi.wready), .s_wdata(axi.wdata), .s_wstrb(axi.wstrb), .s_wlast(axi.wlast),
    .s_bvalid(axi.bvalid), .s_bready(axi.bready), .s_bid(axi.bid), .s_bresp(axi.bresp),
    .psel(apb.psel), .penable(apb.penable), .pwrite(apb.pwrite), .paddr(apb.paddr), .pwdata(apb.pwdata),
    .prdata(apb.prdata), .pready(apb.pready), .pslverr(apb.pslverr),
    .dram_cmd(dram.cmd), .dram_bg(dram.bg), .dram_bank(dram.bank), .dram_row(dram.row), .dram_col(dram.col),
    .dram_wvalid(dram.wvalid), .dram_wdata(dram.wdata), .dram_wmask(dram.wmask),
    .dram_rvalid(dram.rvalid), .dram_rdata(dram.rdata),
    .init_done(prb.init_done), .idle(prb.idle), .bank_state(prb.bank_state));

  timing_t tim_live;
  assign tim_live = u_dut.tim;
  dram_model u_model (.clk, .rst_n, .tim(tim_live), .cmd(dram.cmd), .bg(dram.bg), .bank(dram.bank),
                      .row(dram.row), .col(dram.col), .wvalid(dram.wvalid), .wdata(dram.wdata),
                      .wmask(dram.wmask), .rvalid(dram.rvalid), .rdata(dram.rdata));

  // ---- probe (white-box, coverage and end checks only) ----
  assign prb.drain_mode = u_dut.u_core.drain_mode;
  assign prb.ref_due    = u_dut.u_core.ref_due;
  assign prb.ref_urgent = u_dut.u_core.ref_urgent;
  assign prb.ref_debt   = u_dut.u_core.ref_debt;
  assign prb.hol_mode   = u_dut.u_core.u_sched.hol_mode;
  assign prb.starving   = u_dut.u_core.u_sched.starving;
  assign prb.rq_count   = u_dut.u_core.rq_count;
  assign prb.wq_count   = u_dut.u_core.wq_count;
  assign prb.ev         = u_dut.u_core.ev;
  assign prb.ctrl       = u_dut.ctrl;
  assign prb.pol        = u_dut.pol;
  assign prb.tim        = u_dut.tim;
  assign prb.deq        = u_dut.u_core.rq_deq || u_dut.u_core.wq_deq;
  assign prb.deq_oldest = (u_dut.u_core.u_sched.pick == u_dut.u_core.u_sched.oldest);
  always_comb begin
    prb.model_viol = u_model.n_viol;
    prb.tchk_fail  = u_dut.u_core.u_tchk.n_fail_total;
    prb.cchk_fail  = u_dut.u_core.u_cchk.n_fail_total;
    prb.tchk_tight = 64'(u_dut.u_core.u_tchk.tight);
  end

  initial begin
    uvm_config_db#(axi_vif_t)::set(null, "uvm_test_top", "axi_vif", axi);
    uvm_config_db#(apb_vif_t)::set(null, "uvm_test_top", "apb_vif", apb);
    uvm_config_db#(virtual mc_rst_if)::set(null, "uvm_test_top", "rst_vif", rif);
    uvm_config_db#(probe_vif_t)::set(null, "*", "probe_vif", prb);
    uvm_config_db#(dram_vif_t)::set(null, "*", "dram_vif", dram);
    run_test();
  end

  final mc_coverage::final_dump();
endmodule
