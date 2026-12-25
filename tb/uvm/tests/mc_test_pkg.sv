// mc_test_pkg: agents, register model adapter, environment and tests of the UVM testbench.
`ifndef UVM_MACROS_SVH
  `include "uvm_macros.svh"
`endif

package mc_test_pkg;
  import uvm_pkg::*;
  import mc_cfg_pkg::*;
  import mc_pkg::*;
  import mc_tb_pkg::*;

  `include "mc_axi_item.svh"
  `include "mc_axi_agent.svh"
  `include "mc_apb_agent.svh"
  `include "mc_dram_mon.svh"
  `include "mc_scoreboard.svh"
  `include "mc_reg_sb.svh"
  `include "mc_perf_mon.svh"
  `include "mc_coverage.svh"
  `include "mc_env.svh"
  `include "mc_base_test.svh"
  `include "mc_tests.svh"
endpackage
