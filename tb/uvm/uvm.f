// uvm.f: compile order of the UVM testbench (paths relative to the repo root). The UVM library wrapper
// and the RTL list (rtl/rtl.f) come first; scripts/uvm_build.sh adds them.
tb/model/dram_model.sv
tb/sva/dram_timing_checker.sv
tb/sva/mc_ctrl_checker.sv
tb/sva/mc_bind.sv
tb/uvm/if/mc_ifs.sv
tb/uvm/mc_tb_pkg.sv
tb/uvm/ral/mc_ral_pkg.sv
tb/uvm/tests/mc_test_pkg.sv
tb/uvm/tb_top.sv
