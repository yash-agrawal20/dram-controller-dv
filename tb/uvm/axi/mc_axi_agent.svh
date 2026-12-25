// mc_axi_agent.svh: AXI4 master agent (configuration, driver, monitor, agent, base sequence).
//
// Adapted from the MooresLab bridge's AXI4-Lite master agent. Kept: per-channel driver processes, the
// generation counter for reset, the response watchdog, random READY back-pressure, payload churn while
// VALID is low, and a monitor that rebuilds transactions from the pins only. New for AXI4:
//   - IDs and many outstanding transactions: the driver matches R and B to requests per ID, in order,
//     which is the AXI4 rule; requests of different IDs complete in any order;
//   - bursts: W beats with WLAST, R beats collected until RLAST;
//   - unsupported shapes (LEN, SIZE, BURST, alignment, range) for the controller's SLVERR path;
//   - protocol checks on the slave's outputs: R / B payload stable while VALID waits for READY, RLAST on
//     the right beat, no response for an ID with nothing outstanding, no B before the last W beat.

class mc_axi_cfg extends uvm_object;
  axi_vif_t    vif;
  int unsigned max_outstanding = 32;    // requests accepted and not answered, both directions
  int unsigned rready_pct = 85;         // chance of RREADY high in a cycle
  int unsigned bready_pct = 85;
  int unsigned stall_pct  = 0;          // chance per cycle of starting a READY stall of stall_len cycles
  int unsigned stall_len  = 200;
  bit          churn = 1'b1;            // random payload while VALID is low
  int unsigned hs_timeout  = 200000;    // VALID held without READY
  int unsigned rsp_timeout = 100000;    // accepted request without its response
  `uvm_object_utils(mc_axi_cfg)
  function new(string name = "mc_axi_cfg"); super.new(name); endfunction
endclass

typedef uvm_sequencer #(mc_axi_item) mc_axi_sequencer;

// ======================================================================================== driver
class mc_axi_driver extends uvm_driver #(mc_axi_item);
  `uvm_component_utils(mc_axi_driver)
  mc_axi_cfg   cfg;
  axi_vif_t    vif;
  mc_axi_item  ar_q [$], aw_q [$], w_q [$];
  mc_axi_item  rd_pend [NID][$], wr_pend [NID][$];
  int unsigned n_out;                   // handed to the bus, response not complete
  int unsigned rst_gen;
  bit          r_stall, b_stall;

  function new(string name, uvm_component parent); super.new(name, parent); endfunction

  function void build_phase(uvm_phase phase);
    if (cfg == null) `uvm_fatal("NOCFG", "mc_axi_driver: no cfg")
    vif = cfg.vif;
  endfunction

  task run_phase(uvm_phase phase);
    vif.arvalid <= 1'b0; vif.awvalid <= 1'b0; vif.wvalid <= 1'b0; vif.wlast <= 1'b0;
    vif.rready <= 1'b0; vif.bready <= 1'b0;
    churn_ar(); churn_aw(); churn_w();
    fork
      reset_watch(); ar_proc(); aw_proc(); w_proc(); r_proc(); b_proc(); rsp_watch(); item_loop();
    join_none
  endtask

  protected task item_loop();
    mc_axi_item it;
    forever begin
      seq_item_port.get_next_item(it);
      it.done = 0; it.aborted = 0; it.rdata.delete(); it.n_rbeats = 0; it.rlast_ok = 1;
      it.resp = 2'b00; it.t_addr = 0; it.t_wlast = 0; it.t_done = 0;
      while (n_out >= cfg.max_outstanding) @(posedge vif.clk);
      n_out++;
      if (it.kind == AXI_RD) ar_q.push_back(it);
      else begin aw_q.push_back(it); w_q.push_back(it); end
      if (it.wait_for_response) wait (it.done || it.aborted);
      seq_item_port.item_done();
    end
  endtask

  protected task wait_cycles(int unsigned n);
    repeat (n) @(posedge vif.clk);
  endtask

  protected task ar_proc();
    forever begin
      mc_axi_item it;
      int unsigned g;
      wait (ar_q.size() != 0);
      it = ar_q.pop_front();
      wait (vif.rst_n === 1'b1);
      g = rst_gen;
      wait_cycles(it.addr_delay);
      @(posedge vif.clk);
      if (g != rst_gen) begin abort(it); continue; end
      vif.arvalid <= 1'b1; vif.arid <= it.id; vif.araddr <= it.addr; vif.arlen <= it.len;
      vif.arsize <= it.size; vif.arburst <= it.burst;
      for (int unsigned held = 0; ; held++) begin
        @(posedge vif.clk);
        if (g != rst_gen) break;
        if (vif.arready === 1'b1) begin
          it.t_addr = cycle_now();
          rd_pend[it.id].push_back(it);
          break;
        end
        if (held == cfg.hs_timeout) `uvm_error("AXI-HS-TIMEOUT", "ARVALID held without ARREADY")
      end
      if (g != rst_gen) abort(it);
      vif.arvalid <= 1'b0;
      churn_ar();
    end
  endtask

  protected task aw_proc();
    forever begin
      mc_axi_item it;
      int unsigned g;
      wait (aw_q.size() != 0);
      it = aw_q.pop_front();
      wait (vif.rst_n === 1'b1);
      g = rst_gen;
      wait_cycles(it.addr_delay);
      @(posedge vif.clk);
      if (g != rst_gen) begin abort(it); continue; end
      vif.awvalid <= 1'b1; vif.awid <= it.id; vif.awaddr <= it.addr; vif.awlen <= it.len;
      vif.awsize <= it.size; vif.awburst <= it.burst;
      for (int unsigned held = 0; ; held++) begin
        @(posedge vif.clk);
        if (g != rst_gen) break;
        if (vif.awready === 1'b1) begin
          it.t_addr = cycle_now();
          wr_pend[it.id].push_back(it);
          break;
        end
        if (held == cfg.hs_timeout) `uvm_error("AXI-HS-TIMEOUT", "AWVALID held without AWREADY")
      end
      if (g != rst_gen) abort(it);
      vif.awvalid <= 1'b0;
      churn_aw();
    end
  endtask

  // W beats in AW order (AXI4: no write interleaving). The slave accepts W only after its AW.
  protected task w_proc();
    forever begin
      mc_axi_item it;
      int unsigned g;
      wait (w_q.size() != 0);
      it = w_q.pop_front();
      wait (vif.rst_n === 1'b1);
      g = rst_gen;
      foreach (it.wdata[k]) begin
        wait_cycles(it.w_gap);
        @(posedge vif.clk);
        if (g != rst_gen) break;
        vif.wvalid <= 1'b1; vif.wdata <= it.wdata[k]; vif.wstrb <= it.wstrb[k];
        vif.wlast  <= (k == it.wdata.size() - 1);
        for (int unsigned held = 0; ; held++) begin
          @(posedge vif.clk);
          if (g != rst_gen) break;
          if (vif.wready === 1'b1) break;
          if (held == cfg.hs_timeout) `uvm_error("AXI-HS-TIMEOUT", "WVALID held without WREADY")
        end
        vif.wvalid <= 1'b0; vif.wlast <= 1'b0;
        churn_w();
        if (g != rst_gen) break;
      end
      if (g == rst_gen) it.t_wlast = cycle_now();
    end
  endtask

  // READY policy: random per cycle, plus occasional long stalls (cfg.stall_pct).
  protected task r_proc();
    int unsigned stall = 0;
    forever begin
      @(posedge vif.clk);
      if (vif.rst_n !== 1'b1) begin vif.rready <= 1'b0; continue; end
      if (vif.rvalid === 1'b1 && vif.rready === 1'b1) begin
        int i = int'(vif.rid);
        if (rd_pend[i].size() != 0) begin
          mc_axi_item it = rd_pend[i][0];
          it.rdata.push_back(vif.rdata);
          it.n_rbeats++;
          if (vif.rresp != 2'b00 && it.resp == 2'b00) it.resp = vif.rresp;
          if (vif.rlast === 1'b1) begin
            it.rlast_ok = (it.n_rbeats == int'(it.len) + 1);
            void'(rd_pend[i].pop_front());
            it.t_done = cycle_now(); it.done = 1; n_out--;
          end
        end
      end
      if (stall != 0) stall--;
      else if (cfg.stall_pct != 0 && $urandom_range(0, 999) < cfg.stall_pct) stall = cfg.stall_len;
      vif.rready <= (stall == 0) && ($urandom_range(0, 99) < cfg.rready_pct);
    end
  endtask

  protected task b_proc();
    int unsigned stall = 0;
    forever begin
      @(posedge vif.clk);
      if (vif.rst_n !== 1'b1) begin vif.bready <= 1'b0; continue; end
      if (vif.bvalid === 1'b1 && vif.bready === 1'b1) begin
        int i = int'(vif.bid);
        if (wr_pend[i].size() != 0) begin
          mc_axi_item it = wr_pend[i].pop_front();
          it.resp = vif.bresp; it.t_done = cycle_now(); it.done = 1; n_out--;
        end
      end
      if (stall != 0) stall--;
      else if (cfg.stall_pct != 0 && $urandom_range(0, 999) < cfg.stall_pct) stall = cfg.stall_len;
      vif.bready <= (stall == 0) && ($urandom_range(0, 99) < cfg.bready_pct);
    end
  endtask

  // An accepted request whose response has not started for rsp_timeout cycles.
  protected task rsp_watch();
    forever begin
      wait_cycles(1000);
      for (int i = 0; i < NID; i++) begin
        if (rd_pend[i].size() != 0 && cycle_now() - rd_pend[i][0].t_addr > cfg.rsp_timeout)
          `uvm_error("AXI-RSP-TIMEOUT", $sformatf("no read response: %s", rd_pend[i][0].convert2string()))
        if (wr_pend[i].size() != 0 && cycle_now() - wr_pend[i][0].t_addr > cfg.rsp_timeout)
          `uvm_error("AXI-RSP-TIMEOUT", $sformatf("no write response: %s", wr_pend[i][0].convert2string()))
      end
    end
  endtask

  protected function void abort(mc_axi_item it);
    if (!it.aborted && !it.done) begin it.aborted = 1; n_out--; end
  endfunction

  // Reset at any time: VALIDs low, everything in flight ends as aborted.
  protected task reset_watch();
    forever begin
      @(negedge vif.rst_n);
      rst_gen++;
      vif.arvalid <= 1'b0; vif.awvalid <= 1'b0; vif.wvalid <= 1'b0; vif.wlast <= 1'b0;
      vif.rready <= 1'b0; vif.bready <= 1'b0;
      for (int i = 0; i < NID; i++) begin
        foreach (rd_pend[i][k]) abort(rd_pend[i][k]);
        foreach (wr_pend[i][k]) abort(wr_pend[i][k]);
        rd_pend[i].delete(); wr_pend[i].delete();
      end
    end
  endtask

  protected function void churn_ar();
    vif.arid <= cfg.churn ? ID_W'($urandom) : '0;  vif.araddr <= cfg.churn ? axi_addr_t'({$urandom, $urandom}) : '0;
    vif.arlen <= cfg.churn ? 8'($urandom) : '0;    vif.arsize <= cfg.churn ? 3'($urandom) : '0;
    vif.arburst <= cfg.churn ? 2'($urandom) : '0;
  endfunction
  protected function void churn_aw();
    vif.awid <= cfg.churn ? ID_W'($urandom) : '0;  vif.awaddr <= cfg.churn ? axi_addr_t'({$urandom, $urandom}) : '0;
    vif.awlen <= cfg.churn ? 8'($urandom) : '0;    vif.awsize <= cfg.churn ? 3'($urandom) : '0;
    vif.awburst <= cfg.churn ? 2'($urandom) : '0;
  endfunction
  protected function void churn_w();
    vif.wdata <= cfg.churn ? beat_t'({$urandom, $urandom}) : '0;
    vif.wstrb <= cfg.churn ? bstrb_t'($urandom) : '0;
  endfunction
endclass

// ======================================================================================== monitor
// Publishes, from the pins only:
//   ap_req   a read at its AR handshake, a write at its AW handshake (outstanding bookkeeping)
//   ap_wdat  a write once its last W beat is accepted (data and strobes complete)
//   ap_rsp   a read at its last R beat, a write at its B (resp, data, times)
class mc_axi_monitor extends uvm_monitor;
  `uvm_component_utils(mc_axi_monitor)
  mc_axi_cfg cfg;
  axi_vif_t  vif;
  uvm_analysis_port #(mc_axi_item) ap_req, ap_wdat, ap_rsp;

  mc_axi_item rd_out [NID][$], wr_out [NID][$];
  mc_axi_item w_fill [$];               // AW accepted, W beats still arriving (AW order)
  longint unsigned next_uid = 1;
  int unsigned n_rd, n_wr, n_out_max;
  // previous-edge state for the stability checks
  bit pr_rwait, pr_bwait;
  logic [ID_W-1:0] pr_rid, pr_bid;
  beat_t pr_rdata;
  logic [1:0] pr_rresp, pr_bresp;
  logic pr_rlast;

  function new(string name, uvm_component parent);
    super.new(name, parent);
    ap_req = new("ap_req", this); ap_wdat = new("ap_wdat", this); ap_rsp = new("ap_rsp", this);
  endfunction

  function void build_phase(uvm_phase phase);
    if (cfg == null) `uvm_fatal("NOCFG", "mc_axi_monitor: no cfg")
    vif = cfg.vif;
  endfunction

  function int unsigned outstanding();
    int unsigned n = 0;
    for (int i = 0; i < NID; i++) n += rd_out[i].size() + wr_out[i].size();
    return n;
  endfunction

  // Outstanding transactions whose address handshake came before cycle t (a handshake at t itself is not
  // yet visible to the DUT's state sampled at t).
  function int unsigned outstanding_before(longint unsigned t);
    int unsigned n = 0;
    for (int i = 0; i < NID; i++) begin
      foreach (rd_out[i][k]) if (rd_out[i][k].t_addr < t) n++;
      foreach (wr_out[i][k]) if (wr_out[i][k].t_addr < t) n++;
    end
    return n;
  endfunction

  task run_phase(uvm_phase phase);
    forever begin
      @(posedge vif.clk);
      if (vif.rst_n !== 1'b1) begin
        for (int i = 0; i < NID; i++) begin rd_out[i].delete(); wr_out[i].delete(); end
        w_fill.delete();
        pr_rwait = 0; pr_bwait = 0;
        continue;
      end
      sample();
    end
  endtask

  protected function void sample();
    longint unsigned now = cycle_now();
    bit ar_hs = vif.arvalid === 1'b1 && vif.arready === 1'b1;
    bit aw_hs = vif.awvalid === 1'b1 && vif.awready === 1'b1;
    bit w_hs  = vif.wvalid  === 1'b1 && vif.wready  === 1'b1;
    bit r_hs  = vif.rvalid  === 1'b1 && vif.rready  === 1'b1;
    bit b_hs  = vif.bvalid  === 1'b1 && vif.bready  === 1'b1;

    // slave outputs hold while VALID waits for READY (AXI4 A3.2.1)
    if (pr_rwait && (vif.rvalid !== 1'b1 || vif.rid !== pr_rid || vif.rdata !== pr_rdata
                     || vif.rresp !== pr_rresp || vif.rlast !== pr_rlast))
      `uvm_error("AXI-R-STABLE", "R channel changed while RVALID waited for RREADY")
    if (pr_bwait && (vif.bvalid !== 1'b1 || vif.bid !== pr_bid || vif.bresp !== pr_bresp))
      `uvm_error("AXI-B-STABLE", "B channel changed while BVALID waited for BREADY")
    pr_rwait = vif.rvalid === 1'b1 && vif.rready !== 1'b1;
    pr_bwait = vif.bvalid === 1'b1 && vif.bready !== 1'b1;
    pr_rid = vif.rid; pr_rdata = vif.rdata; pr_rresp = vif.rresp; pr_rlast = vif.rlast;
    pr_bid = vif.bid; pr_bresp = vif.bresp;

    // responses first: they belong to requests accepted at earlier edges
    if (r_hs) begin
      int i = int'(vif.rid);
      if (rd_out[i].size() == 0) `uvm_error("AXI-ORPHAN", $sformatf("R beat for ID %0d with no read outstanding", i))
      else begin
        mc_axi_item it = rd_out[i][0];
        it.rdata.push_back(vif.rdata);
        it.n_rbeats++;
        if (vif.rresp != 2'b00 && it.resp == 2'b00) it.resp = vif.rresp;
        if (vif.rlast === 1'b1 || it.n_rbeats > int'(it.len) + 1) begin
          it.rlast_ok = (vif.rlast === 1'b1) && (it.n_rbeats == int'(it.len) + 1);
          if (!it.rlast_ok)
            `uvm_error("AXI-RLAST", $sformatf("read %s: RLAST after %0d beats, ARLEN+1 = %0d",
                                              it.convert2string(), it.n_rbeats, int'(it.len) + 1))
          void'(rd_out[i].pop_front());
          it.t_done = now; it.done = 1;
          ap_rsp.write(it);
        end
      end
    end
    if (b_hs) begin
      int i = int'(vif.bid);
      if (wr_out[i].size() == 0) `uvm_error("AXI-ORPHAN", $sformatf("B for ID %0d with no write outstanding", i))
      else begin
        mc_axi_item it = wr_out[i].pop_front();
        if (it.t_wlast == 0) `uvm_error("AXI-B-EARLY", $sformatf("B before the last W beat: %s", it.convert2string()))
        it.resp = vif.bresp; it.t_done = now; it.done = 1;
        ap_rsp.write(it);
      end
    end

    // requests
    if (ar_hs) begin
      mc_axi_item it = mc_axi_item::type_id::create("rd");
      it.kind = AXI_RD; it.id = vif.arid; it.addr = vif.araddr; it.len = vif.arlen; it.size = vif.arsize;
      it.burst = vif.arburst; it.t_addr = now; it.uid = next_uid++; it.resp = 2'b00; it.rlast_ok = 1;
      it.use_loc = 0;
      rd_out[it.id].push_back(it);
      n_rd++;
      ap_req.write(it);
    end
    if (aw_hs) begin
      mc_axi_item it = mc_axi_item::type_id::create("wr");
      it.kind = AXI_WR; it.id = vif.awid; it.addr = vif.awaddr; it.len = vif.awlen; it.size = vif.awsize;
      it.burst = vif.awburst; it.t_addr = now; it.uid = next_uid++; it.resp = 2'b00; it.use_loc = 0;
      wr_out[it.id].push_back(it);
      w_fill.push_back(it);
      n_wr++;
      ap_req.write(it);
    end
    if (w_hs) begin
      if (w_fill.size() == 0) `uvm_error("AXI-W-ORPHAN", "W beat accepted with no write address outstanding")
      else begin
        mc_axi_item it = w_fill[0];
        int k = it.wdata.size();
        it.wdata = new[k + 1](it.wdata);
        it.wstrb = new[k + 1](it.wstrb);
        it.wdata[k] = vif.wdata; it.wstrb[k] = vif.wstrb;
        if (k == int'(it.len)) begin
          it.t_wlast = now;
          void'(w_fill.pop_front());
          ap_wdat.write(it);
        end
      end
    end
    if (outstanding() > n_out_max) n_out_max = outstanding();
  endfunction

  function void report_phase(uvm_phase phase);
    `uvm_info("AXIMON", $sformatf("reads %0d writes %0d, most outstanding %0d, still open %0d",
                                  n_rd, n_wr, n_out_max, outstanding()), UVM_LOW)
  endfunction
endclass

// ======================================================================================== agent
class mc_axi_agent extends uvm_agent;
  `uvm_component_utils(mc_axi_agent)
  mc_axi_cfg       cfg;
  mc_axi_sequencer sqr;
  mc_axi_driver    drv;
  mc_axi_monitor   mon;
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  function void build_phase(uvm_phase phase);
    if (!uvm_config_db#(mc_axi_cfg)::get(this, "", "cfg", cfg)) `uvm_fatal("NOCFG", "mc_axi_agent: no cfg")
    mon = mc_axi_monitor::type_id::create("mon", this); mon.cfg = cfg;
    sqr = mc_axi_sequencer::type_id::create("sqr", this);
    drv = mc_axi_driver::type_id::create("drv", this);  drv.cfg = cfg;
  endfunction
  function void connect_phase(uvm_phase phase);
    drv.seq_item_port.connect(sqr.seq_item_export);
  endfunction
endclass
