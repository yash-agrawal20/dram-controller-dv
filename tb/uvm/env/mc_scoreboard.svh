// mc_scoreboard.svh: reference model and scoreboard for the AXI traffic (adapted from the bridge's
// scoreboard: requirement-tagged errors, a response check per transaction, a completion timeout and an
// end-of-test check that nothing is left open; the data model is new).
//
// Reference model: a flat memory, last write wins per address (spec 6), extended to what a posted-write
// controller with many outstanding requests may legally return. Writes to one address enter the write
// buffer in AW order and a read sees exactly the writes that are older than it (D15), so a read returns
//   base  + a prefix of the in-flight writes to its address
// where
//   base      = every write whose B handshake came before the read's AR handshake (it is certainly older),
//   in-flight = the later writes, in AW order, whose data were complete before the read's last R beat
//               (only these can be in the write buffer when the read is scheduled).
// The read must match one prefix, on every byte the model knows. Unwritten memory reads as all ones (the
// DRAM model's value). After a reset during traffic, the addresses written since the controller was last
// idle are unknown (a posted write may or may not have reached DRAM) until written again.
//
// Checks, by tag:
//   SB-DATA        read data matches the reference (supported reads)
//   SB-RRESP       OKAY on every beat of a supported read; SLVERR and zero data on every beat of an
//                  unsupported one (D19)
//   SB-BRESP       OKAY for a supported write, SLVERR for an unsupported one
//   SB-LATENCY     every request answered within cfg_max_latency cycles of its address handshake
//   SB-INCOMPLETE  nothing outstanding at the end of the test
//   SB-CAS-MAP     every CAS on the DRAM bus goes to the bank / row / column of an outstanding request,
//                  decoded by the testbench's own address map (mc_tb_pkg::decode); unsupported requests
//                  never reach the DRAM
//   SB-CAS-LEFT    at the end every write issued its CAS, and the reads that did not are the forwarded ones
// Same-ID order needs no separate check: responses are matched to requests per ID in order, which is the
// AXI rule, so a reordering shows up as SB-DATA, SB-RRESP or SB-BRESP.

typedef struct {
  burst_t          d;
  bmask_t          m;
  longint unsigned t_aw, t_wdone, t_b;
  bit              has_data, has_b;
  longint unsigned uid;
} wrec_t;

class mc_scoreboard extends uvm_component;
  `uvm_component_utils(mc_scoreboard)
  `uvm_analysis_imp_decl(_req)
  `uvm_analysis_imp_decl(_wdat)
  `uvm_analysis_imp_decl(_rsp)
  `uvm_analysis_imp_decl(_cmd)
  uvm_analysis_imp_req  #(mc_axi_item, mc_scoreboard) req_imp;
  uvm_analysis_imp_wdat #(mc_axi_item, mc_scoreboard) wdat_imp;
  uvm_analysis_imp_rsp  #(mc_axi_item, mc_scoreboard) rsp_imp;
  uvm_analysis_imp_cmd  #(mc_dram_cmd, mc_scoreboard) cmd_imp;
  uvm_analysis_port #(mc_axi_item) ap_raw;     // a read that returned an in-flight write's data (coverage)

  probe_vif_t pvif;
  longint unsigned cfg_max_latency = 50000;

  // reference memory, per burst address
  burst_t base [longint];
  bmask_t known [longint];               // bytes whose value the model knows (absent: all known, all ones)
  wrec_t  hist [longint][$];
  longint unsigned dirty [longint];      // written since the controller was last idle: last AW time
  // outstanding requests
  mc_axi_item open_req [longint unsigned];   // by uid
  int unsigned open_ar [longint unsigned];   // AR handshake times of open reads (multiset)
  // DRAM-side expectations: {is_wr, bidx, row, col} -> count
  int unsigned pend_cas [string];
  // tallies since the counters were last cleared (for the end-of-test counter check)
  longint unsigned n_rd_ok, n_rd_err, n_wr_ok, n_wr_err, lat_sum, n_ref_bus, n_fwd_probe;
  // statistics
  int unsigned n_checked, n_raw_seen, n_prefix_max, n_errors;
  // fault injection for the scoreboard self-test: +SB_INJECT=data flips one bit of one read's data,
  // +SB_INJECT=drop loses one write CAS observation (each must fail the run)
  string inject; bit injected;

  function new(string name, uvm_component parent);
    super.new(name, parent);
    req_imp = new("req_imp", this); wdat_imp = new("wdat_imp", this); rsp_imp = new("rsp_imp", this);
    cmd_imp = new("cmd_imp", this); ap_raw = new("ap_raw", this);
  endfunction

  function void build_phase(uvm_phase phase);
    if (!uvm_config_db#(probe_vif_t)::get(this, "", "probe_vif", pvif)) `uvm_fatal("NOVIF", "no probe_vif")
    void'($value$plusargs("SB_INJECT=%s", inject));
    void'($value$plusargs("MAX_LAT=%d", cfg_max_latency));
  endfunction

  function void err(string tag, string msg);
    n_errors++;
    `uvm_error(tag, msg)
  endfunction

  static function longint key_of(axi_addr_t a);
    return longint'(a >> OFFSET_BITS);
  endfunction

  function string cas_key(bit w, dloc_t l);
    return $sformatf("%0d/%0d/%0d/%0d", w, l.bidx, l.row, l.col);
  endfunction

  function void clear_tallies();
    n_rd_ok = 0; n_rd_err = 0; n_wr_ok = 0; n_wr_err = 0; lat_sum = 0; n_ref_bus = 0; n_fwd_probe = 0;
  endfunction

  // ---------------------------------------------------------------- requests
  function void write_req(mc_axi_item it);
    open_req[it.uid] = it;
    if (it.kind == AXI_RD) begin
      open_ar[it.t_addr]++;
      if (it.supported()) begin n_rd_ok++; pend_cas[cas_key(0, decode(it.addr, pvif.ctrl.addr_map))]++; end
      else n_rd_err++;
    end else begin
      if (it.supported()) begin
        wrec_t w;
        longint k = key_of(it.addr);
        w.t_aw = it.t_addr; w.has_data = 0; w.has_b = 0; w.uid = it.uid; w.t_wdone = 0; w.t_b = 0;
        hist[k].push_back(w);
        dirty[k] = it.t_addr;
        n_wr_ok++;
        pend_cas[cas_key(1, decode(it.addr, pvif.ctrl.addr_map))]++;
      end else n_wr_err++;
    end
  endfunction

  function void write_wdat(mc_axi_item it);
    longint k;
    if (!it.supported()) return;
    k = key_of(it.addr);
    if (hist.exists(k)) foreach (hist[k][i]) if (hist[k][i].uid == it.uid) begin
      hist[k][i].d = it.data_burst(); hist[k][i].m = it.mask_burst();
      hist[k][i].has_data = 1; hist[k][i].t_wdone = it.t_wlast;
    end
  endfunction

  // ---------------------------------------------------------------- responses
  function void write_rsp(mc_axi_item it);
    if (!open_req.exists(it.uid)) begin err("SB-ORPHAN", $sformatf("response with no request: %s", it.convert2string())); return; end
    open_req.delete(it.uid);
    if (it.t_done - it.t_addr > cfg_max_latency)
      err("SB-LATENCY", $sformatf("%0d cycles (limit %0d): %s", it.t_done - it.t_addr, cfg_max_latency, it.convert2string()));
    if (it.kind == AXI_WR) check_b(it);
    else check_r(it);
  endfunction

  protected function void check_b(mc_axi_item it);
    longint k = key_of(it.addr);
    if (!it.supported()) begin
      if (it.resp != 2'b10) err("SB-BRESP", $sformatf("unsupported write answered %0d: %s", it.resp, it.convert2string()));
      return;
    end
    if (it.resp != 2'b00) err("SB-BRESP", $sformatf("supported write answered %0d: %s", it.resp, it.convert2string()));
    if (hist.exists(k)) foreach (hist[k][i]) if (hist[k][i].uid == it.uid) begin hist[k][i].has_b = 1; hist[k][i].t_b = it.t_done; end
    fold(k);
  endfunction

  protected function void check_r(mc_axi_item it);
    longint k = key_of(it.addr);
    burst_t got;
    if (open_ar.exists(it.t_addr)) begin
      if (--open_ar[it.t_addr] == 0) open_ar.delete(it.t_addr);
    end
    lat_sum += it.t_done - it.t_addr;
    if (!it.supported()) begin
      bit bad = (it.resp != 2'b10);
      foreach (it.rdata[i]) if (it.rdata[i] != '0) bad = 1;
      if (bad) err("SB-RRESP", $sformatf("unsupported read must give SLVERR and zero data: %s", it.convert2string()));
      return;
    end
    if (it.resp != 2'b00) begin err("SB-RRESP", $sformatf("supported read answered %0d: %s", it.resp, it.convert2string())); return; end
    got = it.rdata_burst();
    if (inject == "data" && !injected) begin got[0] = ~got[0]; injected = 1; end   // self-test
    match(it, k, got);
    fold(k);
  endfunction

  // Is `got` the base plus a prefix of the in-flight writes?
  protected function void match(mc_axi_item it, longint k, burst_t got);
    burst_t  v;
    bmask_t  kn;
    wrec_t   cands [$];
    int      found;
    v  = base.exists(k) ? base[k] : '1;
    kn = known.exists(k) ? known[k] : '1;
    if (hist.exists(k)) foreach (hist[k][i]) begin
      wrec_t w = hist[k][i];
      if (w.has_b && w.t_b < it.t_addr && w.has_data) apply(v, kn, w);
      else if (w.has_data && w.t_wdone <= it.t_done) cands.push_back(w);
      else break;
    end
    found = -1;
    for (int n = 0; n <= cands.size(); n++) begin
      if (n > 0) apply(v, kn, cands[n - 1]);
      if (same(v, kn, got)) begin found = n; break; end
    end
    n_checked++;
    if (found < 0) begin
      v  = base.exists(k) ? base[k] : '1;
      err("SB-DATA", $sformatf("read %s: data %h... matches no prefix of %0d in-flight write(s); committed value %h...",
                               it.convert2string(), got[127:0], cands.size(), v[127:0]));
    end else if (found > 0) begin
      n_raw_seen++;
      if (found > n_prefix_max) n_prefix_max = found;
      ap_raw.write(it);
    end
  endfunction

  protected static function void apply(ref burst_t v, ref bmask_t kn, input wrec_t w);
    for (int b = 0; b < BURST_BYTES; b++) if (w.m[b]) begin v[b * 8 +: 8] = w.d[b * 8 +: 8]; kn[b] = 1'b1; end
  endfunction

  protected static function bit same(burst_t v, bmask_t kn, burst_t got);
    for (int b = 0; b < BURST_BYTES; b++) if (kn[b] && v[b * 8 +: 8] != got[b * 8 +: 8]) return 0;
    return 1;
  endfunction

  // Move writes into the base once no open read can still be older than their B.
  protected function void fold(longint k);
    longint unsigned oldest_ar = '1;
    if (open_ar.first(oldest_ar)) ;
    while (hist.exists(k) && hist[k].size() != 0 && hist[k][0].has_b && hist[k][0].has_data
           && hist[k][0].t_b < oldest_ar) begin
      burst_t v  = base.exists(k) ? base[k] : '1;
      bmask_t kn = known.exists(k) ? known[k] : '1;
      apply(v, kn, hist[k][0]);
      base[k] = v; known[k] = kn;
      void'(hist[k].pop_front());
    end
  endfunction

  // ---------------------------------------------------------------- DRAM bus
  function void write_cmd(mc_dram_cmd c);
    dloc_t l;
    string s;
    if (c.cmd inside {CMD_REF, CMD_REFPB}) n_ref_bus++;
    if (!(c.cmd inside {CMD_RD, CMD_RDA, CMD_WR, CMD_WRA})) return;
    l.bidx = 8'(c.bidx); l.row = ROW_BITS'(c.row); l.col = COL_BITS'(c.col);
    s = cas_key(is_wr(c.cmd), l);
    if (inject == "drop" && !injected && is_wr(c.cmd)) begin injected = 1; return; end   // self-test: lose one CAS
    if (!pend_cas.exists(s) || pend_cas[s] == 0)
      err("SB-CAS-MAP", $sformatf("%s matches no outstanding %s (testbench address map)", c.convert2string(),
                                  is_wr(c.cmd) ? "write" : "read"));
    else if (--pend_cas[s] == 0) pend_cas.delete(s);
  endfunction

  // ---------------------------------------------------------------- per-cycle bookkeeping
  task run_phase(uvm_phase phase);
    bit was_rst = 0;
    forever begin
      @(posedge pvif.clk);
      if (pvif.rst_n !== 1'b1) begin
        if (!was_rst) on_reset();
        was_rst = 1;
        continue;
      end
      was_rst = 0;
      if (pvif.ev.fwd) n_fwd_probe++;
      if (pvif.idle === 1'b1) begin
        longint k;
        longint unsigned now = cycle_now();
        if (dirty.first(k)) do if (dirty[k] < now) dirty.delete(k); while (dirty.next(k));
      end
      if (cycle_now() % 1000 == 0) scan_latency();
    end
  endtask

  protected function void scan_latency();
    longint unsigned u;
    if (open_req.first(u)) do
      if (cycle_now() - open_req[u].t_addr == cfg_max_latency + 1000)
        err("SB-LATENCY", $sformatf("no response %0d cycles after %s", cycle_now() - open_req[u].t_addr,
                                    open_req[u].convert2string()));
    while (open_req.next(u));
  endfunction

  // A reset drops everything in flight; memory written since the last idle point becomes unknown.
  function void on_reset();
    longint k;
    if (hist.first(k)) do begin
      foreach (hist[k][i]) if (hist[k][i].has_data) begin
        burst_t v  = base.exists(k) ? base[k] : '1;
        bmask_t kn = known.exists(k) ? known[k] : '1;
        apply(v, kn, hist[k][i]); base[k] = v; known[k] = kn;
      end
    end while (hist.next(k));
    hist.delete();
    if (dirty.first(k)) do begin if (!base.exists(k)) base[k] = '1; known[k] = '0; end while (dirty.next(k));
    dirty.delete(); open_req.delete(); open_ar.delete(); pend_cas.delete();
    clear_tallies();
  endfunction

  // Called by the test once the traffic has finished.
  function void check_end(longint unsigned forwarded);
    string s;
    int unsigned left_rd = 0;
    longint unsigned u;
    if (open_req.first(u)) do err("SB-INCOMPLETE", $sformatf("never answered: %s", open_req[u].convert2string()));
    while (open_req.next(u));
    if (pend_cas.first(s)) do begin
      if (s.substr(0, 0) == "1") err("SB-CAS-LEFT", $sformatf("write %s never issued its CAS (%0d)", s, pend_cas[s]));
      else left_rd += pend_cas[s];
    end while (pend_cas.next(s));
    if (left_rd != forwarded)
      err("SB-CAS-LEFT", $sformatf("%0d supported reads issued no CAS, but %0d were forwarded", left_rd, forwarded));
  endfunction

  function void report_phase(uvm_phase phase);
    `uvm_info("SB", $sformatf("reads checked %0d (%0d saw an in-flight write, longest prefix %0d), errors %0d",
                              n_checked, n_raw_seen, n_prefix_max, n_errors), UVM_LOW)
  endfunction
endclass
