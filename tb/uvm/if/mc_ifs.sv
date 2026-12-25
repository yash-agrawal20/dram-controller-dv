// mc_ifs.sv: the four interfaces of the UVM testbench.
//   mc_axi_if   AXI4 traffic port (the agent is the master; mc_lite is the slave)
//   mc_apb_if   APB3 configuration port (the agent is the master)
//   mc_dram_if  DRAM command / data bus, observed only (the DRAM model drives rvalid / rdata)
//   mc_rst_if   reset, driven by the test
//   mc_probe_if white-box status the coverage model and the end-of-test checks read (tb_top drives it
//               from hierarchical references; nothing in it is used to predict expected values)
//
// Drive / sample convention (as in the MooresLab bridge environment): drivers change DUT inputs with
// nonblocking assignments right after a rising edge; monitors sample at the rising edge, before the DUT's
// nonblocking updates, so they see exactly what the DUT sampled at that edge.

interface mc_axi_if (input logic clk, input logic rst_n);
  import mc_cfg_pkg::*;
  import mc_pkg::*;
  logic                  arvalid, arready;
  logic [ID_W-1:0]       arid;
  logic [AXI_ADDR_W-1:0] araddr;
  logic [7:0]            arlen;
  logic [2:0]            arsize;
  logic [1:0]            arburst;
  logic                  rvalid, rready, rlast;
  logic [ID_W-1:0]       rid;
  logic [AXI_DW-1:0]     rdata;
  logic [1:0]            rresp;
  logic                  awvalid, awready;
  logic [ID_W-1:0]       awid;
  logic [AXI_ADDR_W-1:0] awaddr;
  logic [7:0]            awlen;
  logic [2:0]            awsize;
  logic [1:0]            awburst;
  logic                  wvalid, wready, wlast;
  logic [AXI_DW-1:0]     wdata;
  logic [AXI_DW/8-1:0]   wstrb;
  logic                  bvalid, bready;
  logic [ID_W-1:0]       bid;
  logic [1:0]            bresp;
endinterface

interface mc_apb_if (input logic clk, input logic rst_n);
  logic        psel, penable, pwrite, pready, pslverr;
  logic [11:0] paddr;
  logic [31:0] pwdata, prdata;
endinterface

interface mc_dram_if (input logic clk, input logic rst_n);
  import mc_cfg_pkg::*;
  import mc_pkg::*;
  cmd_e                 cmd;
  logic [BG_W-1:0]      bg;
  logic [BANK_BITS-1:0] bank;
  logic [ROW_BITS-1:0]  row;
  logic [COL_BITS-1:0]  col;
  logic                 wvalid, rvalid;
  logic [DATA_W-1:0]    wdata, rdata;
  logic [DATA_W/8-1:0]  wmask;
endinterface

interface mc_probe_if (input logic clk, input logic rst_n);
  import mc_cfg_pkg::*;
  import mc_pkg::*;
  logic              init_done, idle, drain_mode, ref_due, ref_urgent, hol_mode, starving;
  logic [DEBT_W-1:0] ref_debt;
  logic [QIDX_W:0]   rq_count, wq_count;
  ev_t               ev;
  ctrl_t             ctrl;
  pol_t              pol;
  timing_t           tim;
  logic              deq, deq_oldest;       // a request left a queue this cycle; it was the oldest queued
  bank_state_e       bank_state [N_BANKS];
  int                model_viol, tchk_fail, cchk_fail;   // DRAM model violations, SVA failures (running)
  logic [63:0]       tchk_tight;            // command-bus checker: rule met at exactly its minimum gap
endinterface

interface mc_rst_if (input logic clk);
  logic rst_n;
endinterface
