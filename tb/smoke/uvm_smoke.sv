// Stage 1 UVM smoke test: UVM 2020.3.2 on Verilator from this repo's paths, with the features the
// real environment needs: a constrained-random item (z3 solver), a covergroup, a config_db handle
// to the DUT interface and the profile package. Passes only if every check below holds.
// UVM macros come from uvm_pkg_all_v2020_3_2_nodpi.svh, compiled first (see scripts/smoke_uvm.sh).

interface smoke_if (input logic clk);
  logic [7:0] probe;
endinterface

package smoke_pkg;
  import uvm_pkg::*;
  import mc_cfg_pkg::*;

  class smoke_item extends uvm_sequence_item;
    rand bit [3:0]  bank;
    rand bit [15:0] row;
    rand bit        is_write;
    constraint c_bank { bank < N_BANKS; }
    constraint c_row  { row inside {[0:15]}; }
    constraint c_mix  { is_write dist {1 := 3, 0 := 7}; }
    `uvm_object_utils(smoke_item)
    function new(string name = "smoke_item"); super.new(name); endfunction
  endclass

  class smoke_test extends uvm_test;
    `uvm_component_utils(smoke_test)
    virtual smoke_if vif;
    int n_writes;
    covergroup cg with function sample(bit [3:0] b, bit w);
      cp_bank : coverpoint b { bins all[] = {[0:N_BANKS-1]}; }
      cp_op   : coverpoint w;
    endgroup
    function new(string name, uvm_component parent);
      super.new(name, parent);
      cg = new();
    endfunction
    function void build_phase(uvm_phase phase);
      if (!uvm_config_db#(virtual smoke_if)::get(this, "", "vif", vif))
        `uvm_fatal("SMOKE", "no virtual interface")
    endfunction
    task run_phase(uvm_phase phase);
      smoke_item it = smoke_item::type_id::create("it");
      phase.raise_objection(this);
      repeat (200) begin
        @(posedge vif.clk);
        if (!it.randomize()) `uvm_error("SMOKE", "randomize() failed (z3 not found?)")
        if (it.bank >= N_BANKS || it.row > 15) `uvm_error("SMOKE", "constraint violated")
        n_writes += it.is_write;
        cg.sample(it.bank, it.is_write);
      end
      phase.drop_objection(this);
    endtask
    function void report_phase(uvm_phase phase);
      real cov = cg.get_coverage();
      `uvm_info("SMOKE", $sformatf("profile %0d: %0d/200 writes, coverage %0.1f%%, probe %0h",
                PROFILE_ID, n_writes, cov, vif.probe), UVM_NONE)
      if (n_writes < 30 || n_writes > 90) `uvm_error("SMOKE", "dist constraint not honoured")
      if (cov < 100.0) `uvm_error("SMOKE", "covergroup not closed")
      if (uvm_report_server::get_server().get_severity_count(UVM_ERROR) == 0)
        $display("MC_SMOKE_RESULT: PASS");
    endfunction
  endclass
endpackage

module uvm_smoke_top;
  import uvm_pkg::*;
  logic clk = 1'b0;
  always #5 clk = ~clk;
  smoke_if sif (.clk(clk));
  cfg_smoke dut (.clk(clk), .probe(sif.probe));
  initial begin
    uvm_config_db#(virtual smoke_if)::set(null, "uvm_test_top", "vif", sif);
    run_test("smoke_test");
  end
endmodule
