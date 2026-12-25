// mc_apb_agent.svh: APB3 master agent and the register-model adapter.
//
// The MooresLab bridge's APB agent was a slave (a responder behind the bridge); mc_lite's APB port is a
// slave, so the agent here is a master. Kept from the bridge: the transfer item observed from the pins
// (address, direction, data, PSLVERR, wait states), the monitor's phase reconstruction, and the adapter
// pattern of its AXI4-Lite RAL adapter (PSLVERR -> UVM_NOT_OK, so a refused write never updates the mirror).

class mc_apb_item extends uvm_sequence_item;
  rand logic [11:0] addr;
  rand bit          write;
  rand logic [31:0] wdata;
  logic [31:0]      rdata;
  bit               slverr;
  int unsigned      waits;
  bit               idle_at;        // the controller's `idle` output at the completing edge (monitor only)
  longint unsigned  t_end;
  `uvm_object_utils(mc_apb_item)
  function new(string name = "mc_apb_item"); super.new(name); endfunction
  function string convert2string();
    return $sformatf("APB %s 0x%03h %s %h%s", write ? "WR" : "RD", addr, write ? "<-" : "->",
                     write ? wdata : rdata, slverr ? " PSLVERR" : "");
  endfunction
endclass

class mc_apb_cfg extends uvm_object;
  apb_vif_t vif;
  bit churn = 1'b1;                 // random PADDR / PWDATA / PWRITE while PSEL is low
  `uvm_object_utils(mc_apb_cfg)
  function new(string name = "mc_apb_cfg"); super.new(name); endfunction
endclass

typedef uvm_sequencer #(mc_apb_item) mc_apb_sequencer;

class mc_apb_driver extends uvm_driver #(mc_apb_item);
  `uvm_component_utils(mc_apb_driver)
  mc_apb_cfg cfg;
  apb_vif_t  vif;
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  function void build_phase(uvm_phase phase); vif = cfg.vif; endfunction

  task run_phase(uvm_phase phase);
    mc_apb_item it;
    vif.psel <= 1'b0; vif.penable <= 1'b0;
    churn();
    forever begin
      seq_item_port.get_next_item(it);
      wait (vif.rst_n === 1'b1);
      @(posedge vif.clk);
      vif.psel <= 1'b1; vif.penable <= 1'b0; vif.pwrite <= it.write; vif.paddr <= it.addr;
      vif.pwdata <= it.write ? it.wdata : (cfg.churn ? $urandom : 32'h0);
      @(posedge vif.clk);
      vif.penable <= 1'b1;
      it.waits = 0;
      forever begin
        @(posedge vif.clk);
        if (vif.pready === 1'b1) break;
        it.waits++;
      end
      it.rdata = vif.prdata; it.slverr = (vif.pslverr === 1'b1);
      vif.psel <= 1'b0; vif.penable <= 1'b0;
      churn();
      seq_item_port.item_done();
    end
  endtask

  protected function void churn();
    vif.paddr  <= cfg.churn ? 12'($urandom) : '0;
    vif.pwdata <= cfg.churn ? $urandom : '0;
    vif.pwrite <= cfg.churn ? 1'($urandom) : '0;
  endfunction
endclass

class mc_apb_monitor extends uvm_monitor;
  `uvm_component_utils(mc_apb_monitor)
  mc_apb_cfg  cfg;
  apb_vif_t   vif;
  probe_vif_t pvif;
  uvm_analysis_port #(mc_apb_item) ap;
  function new(string name, uvm_component parent); super.new(name, parent); ap = new("ap", this); endfunction
  function void build_phase(uvm_phase phase);
    vif = cfg.vif;
    if (!uvm_config_db#(probe_vif_t)::get(this, "", "probe_vif", pvif)) `uvm_fatal("NOVIF", "no probe_vif")
  endfunction
  task run_phase(uvm_phase phase);
    mc_apb_item it;
    bit in_access = 0;
    forever begin
      @(posedge vif.clk);
      if (vif.rst_n !== 1'b1) begin in_access = 0; continue; end
      if (vif.psel === 1'b1 && vif.penable !== 1'b1) begin          // SETUP
        it = mc_apb_item::type_id::create("apb");
        it.addr = vif.paddr; it.write = vif.pwrite; it.wdata = vif.pwdata; it.waits = 0;
        in_access = 1;
      end else if (in_access && vif.psel === 1'b1 && vif.penable === 1'b1) begin
        if (vif.paddr !== it.addr || vif.pwrite !== it.write || (it.write && vif.pwdata !== it.wdata))
          `uvm_error("APB-STABLE", "PADDR / PWRITE / PWDATA changed between SETUP and ACCESS")
        if (vif.pready === 1'b1) begin
          it.rdata = vif.prdata; it.slverr = (vif.pslverr === 1'b1); it.t_end = cycle_now();
          it.idle_at = pvif.idle;
          in_access = 0;
          ap.write(it);
        end else it.waits++;
      end
    end
  endtask
endclass

class mc_apb_agent extends uvm_agent;
  `uvm_component_utils(mc_apb_agent)
  mc_apb_cfg       cfg;
  mc_apb_sequencer sqr;
  mc_apb_driver    drv;
  mc_apb_monitor   mon;
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  function void build_phase(uvm_phase phase);
    if (!uvm_config_db#(mc_apb_cfg)::get(this, "", "cfg", cfg)) `uvm_fatal("NOCFG", "mc_apb_agent: no cfg")
    mon = mc_apb_monitor::type_id::create("mon", this); mon.cfg = cfg;
    sqr = mc_apb_sequencer::type_id::create("sqr", this);
    drv = mc_apb_driver::type_id::create("drv", this);  drv.cfg = cfg;
  endfunction
  function void connect_phase(uvm_phase phase); drv.seq_item_port.connect(sqr.seq_item_export); endfunction
endclass

// Register-model adapter: PSLVERR becomes UVM_NOT_OK, so UVM skips the mirror update of a refused write.
class mc_apb_adapter extends uvm_reg_adapter;
  `uvm_object_utils(mc_apb_adapter)
  function new(string name = "mc_apb_adapter");
    super.new(name);
    supports_byte_enable = 0;
    provides_responses   = 0;
  endfunction
  virtual function uvm_sequence_item reg2bus(const ref uvm_reg_bus_op rw);
    mc_apb_item it = mc_apb_item::type_id::create("reg");
    it.addr = 12'(rw.addr); it.write = (rw.kind == UVM_WRITE); it.wdata = 32'(rw.data);
    return it;
  endfunction
  virtual function void bus2reg(uvm_sequence_item bus_item, ref uvm_reg_bus_op rw);
    mc_apb_item it;
    if (!$cast(it, bus_item)) `uvm_fatal("ADAPT", "not an mc_apb_item")
    rw.kind   = it.write ? UVM_WRITE : UVM_READ;
    rw.addr   = it.addr;
    rw.data   = it.write ? it.wdata : it.rdata;
    rw.status = it.slverr ? UVM_NOT_OK : UVM_IS_OK;
  endfunction
endclass
