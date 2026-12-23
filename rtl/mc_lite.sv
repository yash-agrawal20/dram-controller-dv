// mc_lite: the DRAM controller top level (spec 3.1): AXI4 slave (subset) for traffic, APB3 slave for
// configuration and counters, and the abstract DRAM command / data bus ("DFI-style", not DFI-compliant).
//
// [D23] "Idle" for the idle-only registers (P7) covers the front end as well as the core: no AXI
// transaction between its address handshake and its response, nothing queued, in flight or refreshing.
module mc_lite
  import mc_cfg_pkg::*;
  import mc_pkg::*;
(
  input  logic                    clk,
  input  logic                    rst_n,
  // AXI4 slave
  input  logic                    s_arvalid,
  output logic                    s_arready,
  input  logic [ID_W-1:0]         s_arid,
  input  logic [AXI_ADDR_W-1:0]   s_araddr,
  input  logic [7:0]              s_arlen,
  input  logic [2:0]              s_arsize,
  input  logic [1:0]              s_arburst,
  output logic                    s_rvalid,
  input  logic                    s_rready,
  output logic [ID_W-1:0]         s_rid,
  output logic [AXI_DW-1:0]       s_rdata,
  output logic [1:0]              s_rresp,
  output logic                    s_rlast,
  input  logic                    s_awvalid,
  output logic                    s_awready,
  input  logic [ID_W-1:0]         s_awid,
  input  logic [AXI_ADDR_W-1:0]   s_awaddr,
  input  logic [7:0]              s_awlen,
  input  logic [2:0]              s_awsize,
  input  logic [1:0]              s_awburst,
  input  logic                    s_wvalid,
  output logic                    s_wready,
  input  logic [AXI_DW-1:0]       s_wdata,
  input  logic [AXI_DW/8-1:0]     s_wstrb,
  input  logic                    s_wlast,
  output logic                    s_bvalid,
  input  logic                    s_bready,
  output logic [ID_W-1:0]         s_bid,
  output logic [1:0]              s_bresp,
  // APB3 slave
  input  logic                    psel,
  input  logic                    penable,
  input  logic                    pwrite,
  input  logic [11:0]             paddr,
  input  logic [31:0]             pwdata,
  output logic [31:0]             prdata,
  output logic                    pready,
  output logic                    pslverr,
  // DRAM command / data bus
  output cmd_e                    dram_cmd,
  output logic [BG_W-1:0]         dram_bg,
  output logic [BANK_BITS-1:0]    dram_bank,
  output logic [ROW_BITS-1:0]     dram_row,
  output logic [COL_BITS-1:0]     dram_col,
  output logic                    dram_wvalid,
  output logic [DATA_W-1:0]       dram_wdata,
  output logic [DATA_W/8-1:0]     dram_wmask,
  input  logic                    dram_rvalid,
  input  logic [DATA_W-1:0]       dram_rdata,
  // status for the testbench (also readable over APB)
  output logic                    init_done,
  output logic                    idle,
  output bank_state_e             bank_state [N_BANKS]
);
  timing_t tim;
  ctrl_t   ctrl;
  pol_t    pol;

  logic                   rd_req_valid, rd_req_ready, rd_req_err, wr_req_valid, wr_req_ready;
  logic [ID_W-1:0]        rd_req_id, wr_req_id, rsp_id;
  logic [ADDR_BITS-1:0]   rd_req_addr, wr_req_addr;
  logic [7:0]             rd_req_len, rsp_len, rd_open;
  logic [BURST_W-1:0]     wr_req_data, rsp_data;
  logic [BURST_BYTES-1:0] wr_req_mask;
  logic                   rsp_valid, rsp_ready, rsp_err;
  logic                   core_idle, fe_idle, drain_mode, ev_rd, ev_wr;
  logic                   err_ref_overflow, err_wr_late, err_rd_orphan;
  logic [QIDX_W:0]        rq_count, wq_count;
  logic [DEBT_W-1:0]      ref_debt;
  ev_t                    ev;

  axi_fe u_fe (
    .clk, .rst_n,
    .s_arvalid, .s_arready, .s_arid, .s_araddr, .s_arlen, .s_arsize, .s_arburst,
    .s_rvalid, .s_rready, .s_rid, .s_rdata, .s_rresp, .s_rlast,
    .s_awvalid, .s_awready, .s_awid, .s_awaddr, .s_awlen, .s_awsize, .s_awburst,
    .s_wvalid, .s_wready, .s_wdata, .s_wstrb, .s_wlast,
    .s_bvalid, .s_bready, .s_bid, .s_bresp,
    .rd_req_valid, .rd_req_ready, .rd_req_id, .rd_req_addr, .rd_req_err, .rd_req_len,
    .wr_req_valid, .wr_req_ready, .wr_req_id, .wr_req_addr, .wr_req_data, .wr_req_mask,
    .rsp_valid, .rsp_ready, .rsp_id, .rsp_err, .rsp_len, .rsp_data,
    .fe_idle, .ev_rd, .ev_wr, .rd_open);

  mc_core u_core (
    .clk, .rst_n, .tim, .ctrl, .pol,
    .rd_req_valid, .rd_req_ready, .rd_req_id, .rd_req_addr, .rd_req_err, .rd_req_len,
    .wr_req_valid, .wr_req_ready, .wr_req_id, .wr_req_addr, .wr_req_data, .wr_req_mask,
    .rsp_valid, .rsp_ready, .rsp_id, .rsp_err, .rsp_len, .rsp_data,
    .dram_cmd, .dram_bg, .dram_bank, .dram_row, .dram_col, .dram_wvalid, .dram_wdata, .dram_wmask,
    .dram_rvalid, .dram_rdata,
    .init_done, .idle(core_idle), .drain_mode, .rq_count, .wq_count, .ev, .ref_debt,
    .err_ref_overflow, .err_wr_late, .err_rd_orphan, .bank_state);

  assign idle = core_idle && fe_idle;

  apb_regs u_regs (
    .clk, .rst_n, .psel, .penable, .pwrite, .paddr, .pwdata, .prdata, .pready, .pslverr,
    .tim, .ctrl, .pol,
    .init_done, .idle, .drain_mode, .ref_debt, .rq_count, .wq_count,
    .err_ref_overflow, .err_wr_late, .err_rd_orphan,
    .ev, .ev_rd, .ev_wr, .rd_open);
endmodule
