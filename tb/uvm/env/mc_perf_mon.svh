// mc_perf_mon.svh: performance monitor (new). Read latency histogram, bandwidth and row-hit rate,
// printed as one PERF line and written as CSV for the Python performance study (Stage 9).
//
// +PERF_CSV=<file>  one row per completed request: kind,id,addr,t_addr,t_done,latency,resp
// The PERF line: reads / writes completed, mean / p50 / p99 / max read latency (AR handshake to last R
// beat, cycles), data bandwidth in bytes per cycle over the traffic window (first address handshake to
// last response), and the bus-level hit / miss / conflict split from the command monitor.

class mc_perf_mon extends uvm_component;
  `uvm_component_utils(mc_perf_mon)
  `uvm_analysis_imp_decl(_prsp)
  `uvm_analysis_imp_decl(_pcmd)
  uvm_analysis_imp_prsp #(mc_axi_item, mc_perf_mon) rsp_imp;
  uvm_analysis_imp_pcmd #(mc_dram_cmd, mc_perf_mon) cmd_imp;

  localparam int HBIN = 32, NHB = 64;        // histogram: 32-cycle bins, the last one open-ended
  int unsigned     hist [NHB];
  int unsigned     lat [$];
  int unsigned     n_rd, n_wr, n_hit, n_miss, n_conf;
  longint unsigned bytes, t_first, t_last;
  int              fd;
  string           csv;

  function new(string name, uvm_component parent);
    super.new(name, parent);
    rsp_imp = new("rsp_imp", this); cmd_imp = new("cmd_imp", this);
  endfunction

  function void build_phase(uvm_phase phase);
    if ($value$plusargs("PERF_CSV=%s", csv)) begin
      fd = $fopen(csv, "w");
      if (fd != 0) $fdisplay(fd, "kind,id,addr,t_addr,t_done,latency,resp");
    end
  endfunction

  function void write_prsp(mc_axi_item it);
    int unsigned l = int'(it.t_done - it.t_addr);
    if (t_first == 0 || it.t_addr < t_first) t_first = it.t_addr;
    if (it.t_done > t_last) t_last = it.t_done;
    if (it.supported() && it.resp == 2'b00) bytes += BURST_BYTES;
    if (it.kind == AXI_RD) begin
      n_rd++; lat.push_back(l);
      hist[(l / HBIN < NHB) ? l / HBIN : NHB - 1]++;
    end else n_wr++;
    if (fd != 0) $fdisplay(fd, "%s,%0d,0x%0h,%0d,%0d,%0d,%0d", it.kind == AXI_RD ? "R" : "W", it.id, it.addr,
                           it.t_addr, it.t_done, l, it.resp);
  endfunction

  function void write_pcmd(mc_dram_cmd c);
    case (c.cls)
      BUS_HIT: n_hit++;
      BUS_MISS: n_miss++;
      BUS_CONFLICT: n_conf++;
      default: ;
    endcase
  endfunction

  function int unsigned pct(int p);
    int unsigned s [$];
    if (lat.size() == 0) return 0;
    s = lat;
    s.sort();
    return s[(s.size() - 1) * p / 100];
  endfunction

  function real mean_lat();
    longint unsigned sum = 0;
    foreach (lat[i]) sum += lat[i];
    return lat.size() ? real'(sum) / lat.size() : 0.0;
  endfunction

  function void report_phase(uvm_phase phase);
    int unsigned ncas = n_hit + n_miss + n_conf;
    real bw = (t_last > t_first) ? real'(bytes) / real'(t_last - t_first) : 0.0;
    string h = "";
    $display("PERF reads %0d writes %0d lat_mean %0.1f p50 %0d p99 %0d max %0d bw_Bpc %0.2f bus_hit %0d miss %0d conflict %0d hit_rate %0.3f",
             n_rd, n_wr, mean_lat(), pct(50), pct(99), pct(100), bw, n_hit, n_miss, n_conf,
             ncas ? real'(n_hit) / ncas : 0.0);
    for (int i = 0; i < NHB; i++) if (hist[i] != 0) h = {h, $sformatf(" %0d:%0d", i * HBIN, hist[i])};
    $display("PERF_HIST bin%0d%s", HBIN, h);
    if (fd != 0) $fclose(fd);
  endfunction
endclass
