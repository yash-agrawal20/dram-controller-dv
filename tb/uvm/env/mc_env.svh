// mc_env.svh: the environment. Agents, the DRAM command monitor, scoreboards, coverage, the performance
// monitor and the register model (frontdoor through the APB agent, auto-predict: a refused write
// (PSLVERR -> UVM_NOT_OK) leaves the mirror unchanged).
//
// The environment also turns the HDL-side checkers into UVM errors as they fire, so a failure is reported
// at its time and fails the run (scripts/uvm_run.sh counts UVM_ERROR):
//   DRAM-MODEL   the checking DRAM model reported a timing / protocol / data-bus violation (Stage 3)
//   SVA          the command-bus or controller assertion checker failed (Stage 5)
//   SCHED-FCFS   in FCFS mode a request left a queue while an older one was queued (D11)

class mc_env extends uvm_env;
  `uvm_component_utils(mc_env)
  mc_axi_agent   axi;
  mc_apb_agent   apb;
  mc_dram_mon    dmon;
  mc_scoreboard  sb;
  mc_reg_sb      rsb;
  mc_perf_mon    perf;
  mc_coverage    cov;
  mc_ral_pkg::mc_reg_block regs;
  mc_apb_adapter adapter;
  probe_vif_t    pvif;
  int unsigned   n_hdl_errors;

  function new(string name, uvm_component parent); super.new(name, parent); endfunction

  function void build_phase(uvm_phase phase);
    if (!uvm_config_db#(probe_vif_t)::get(this, "", "probe_vif", pvif)) `uvm_fatal("NOVIF", "no probe_vif")
    axi  = mc_axi_agent::type_id::create("axi", this);
    apb  = mc_apb_agent::type_id::create("apb", this);
    dmon = mc_dram_mon::type_id::create("dmon", this);
    sb   = mc_scoreboard::type_id::create("sb", this);
    rsb  = mc_reg_sb::type_id::create("rsb", this);
    perf = mc_perf_mon::type_id::create("perf", this);
    cov  = mc_coverage::type_id::create("cov", this);
    regs = mc_ral_pkg::mc_reg_block::type_id::create("regs");
    regs.build();
    adapter = mc_apb_adapter::type_id::create("adapter");
  endfunction

  function void connect_phase(uvm_phase phase);
    axi.mon.ap_req.connect(sb.req_imp);
    axi.mon.ap_wdat.connect(sb.wdat_imp);
    axi.mon.ap_rsp.connect(sb.rsp_imp);
    axi.mon.ap_rsp.connect(perf.rsp_imp);
    axi.mon.ap_rsp.connect(cov.rsp_imp);
    dmon.ap.connect(sb.cmd_imp);
    dmon.ap.connect(perf.cmd_imp);
    dmon.ap.connect(cov.cmd_imp);
    apb.mon.ap.connect(rsb.analysis_export);
    sb.ap_raw.connect(cov.raw_imp);
    rsb.axi_mon = axi.mon;
    rsb.cov     = cov;
    cov.axi_mon = axi.mon;
    regs.default_map.set_sequencer(apb.sqr, adapter);
    regs.default_map.set_auto_predict(1);
  endfunction

  task run_phase(uvm_phase phase);
    int mv = 0, tf = 0, cf = 0;
    forever begin
      @(posedge pvif.clk);
      if (pvif.model_viol > mv) begin n_hdl_errors++; `uvm_error("DRAM-MODEL", $sformatf("DRAM model: %0d new violation(s), see the DRAM_MODEL lines above", pvif.model_viol - mv)) end
      if (pvif.tchk_fail > tf)  begin n_hdl_errors++; `uvm_error("SVA", $sformatf("command-bus checker: %0d new failure(s), see SVA FAIL above", pvif.tchk_fail - tf)) end
      if (pvif.cchk_fail > cf)  begin n_hdl_errors++; `uvm_error("SVA", $sformatf("controller checker: %0d new failure(s), see SVA FAIL above", pvif.cchk_fail - cf)) end
      mv = pvif.model_viol; tf = pvif.tchk_fail; cf = pvif.cchk_fail;
      if (pvif.rst_n === 1'b1 && !pvif.ctrl.sched_mode && pvif.deq && !pvif.deq_oldest)
        `uvm_error("SCHED-FCFS", "FCFS: a request left its queue while an older request was queued (D11)")
    end
  endtask
endclass
