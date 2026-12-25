// mc_dram_mon.svh: DRAM command monitor (new). Turns the command bus into transactions.
//
// Every non-NOP command becomes an mc_dram_cmd, published on `ap` at the edge it is sampled. The monitor
// keeps its own view of which row each bank has open (ACT opens; PRE, PREA, RDA and WRA close), so a CAS
// carries the row it reads or writes even though the bus row field is meaningful only for ACT. It also
// classifies each CAS from the bus alone, for the performance monitor:
//   hit       no ACT to the bank since its previous CAS
//   miss      an ACT, and the bank had been closed (by a PRE of nothing, an auto-precharge or refresh)
//   conflict  an ACT that followed an explicit PRE of a different open row
// (The controller's ROW_* counters classify per request instead (D20); the two are reported side by side.)

typedef enum { BUS_HIT, BUS_MISS, BUS_CONFLICT, BUS_NONE } bus_cls_e;

class mc_dram_cmd extends uvm_object;
  cmd_e            cmd;
  int              bidx, bg, row, col;
  bus_cls_e        cls;        // CAS only
  bit              prev_cas_wr, have_prev_cas;   // the previous CAS (any bank): direction
  int              prev_cas_bg;
  longint unsigned prev_cas_t, t;
  `uvm_object_utils(mc_dram_cmd)
  function new(string name = "mc_dram_cmd"); super.new(name); endfunction
  function string convert2string();
    return $sformatf("%s b%0d row %0d col %0d @%0d", cmd.name(), bidx, row, col, t);
  endfunction
endclass

class mc_dram_mon extends uvm_monitor;
  `uvm_component_utils(mc_dram_mon)
  dram_vif_t vif;
  uvm_analysis_port #(mc_dram_cmd) ap;
  bit  open [N_BANKS];
  int  open_row [N_BANKS];
  bit  act_since_cas [N_BANKS], pre_conflict [N_BANKS];
  int  n_cmd [16];
  bit  have_prev; bit prev_wr; int prev_bg; longint unsigned prev_t;

  function new(string name, uvm_component parent); super.new(name, parent); ap = new("ap", this); endfunction
  function void build_phase(uvm_phase phase);
    if (!uvm_config_db#(dram_vif_t)::get(this, "", "dram_vif", vif)) `uvm_fatal("NOVIF", "no dram_vif")
  endfunction

  function void clear();
    foreach (open[b]) begin open[b] = 0; open_row[b] = 0; act_since_cas[b] = 0; pre_conflict[b] = 0; end
    have_prev = 0;
  endfunction

  task run_phase(uvm_phase phase);
    clear();
    forever begin
      @(posedge vif.clk);
      if (vif.rst_n !== 1'b1) begin clear(); continue; end
      if (vif.cmd != CMD_NOP) sample();
    end
  endtask

  protected function void sample();
    mc_dram_cmd c = mc_dram_cmd::type_id::create("cmd");
    int b;
    c.cmd = vif.cmd; c.bg = int'(vif.bg); c.t = cycle_now(); c.col = int'(vif.col); c.cls = BUS_NONE;
    b = bidx_of(c.bg, int'(vif.bank));
    c.bidx = b;
    c.row = (vif.cmd == CMD_ACT) ? int'(vif.row) : open_row[b < N_BANKS ? b : 0];
    n_cmd[int'(vif.cmd)]++;
    if (b < N_BANKS) case (vif.cmd)
      CMD_ACT: begin open[b] = 1; open_row[b] = int'(vif.row); act_since_cas[b] = 1; end
      CMD_PRE: begin pre_conflict[b] = open[b]; open[b] = 0; end
      CMD_PREA: foreach (open[k]) begin pre_conflict[k] = 0; open[k] = 0; end
      CMD_RD, CMD_WR, CMD_RDA, CMD_WRA: begin
        c.cls = !act_since_cas[b] ? BUS_HIT : (pre_conflict[b] ? BUS_CONFLICT : BUS_MISS);
        c.have_prev_cas = have_prev; c.prev_cas_wr = prev_wr; c.prev_cas_bg = prev_bg; c.prev_cas_t = prev_t;
        have_prev = 1; prev_wr = is_wr(vif.cmd); prev_bg = c.bg; prev_t = c.t;
        act_since_cas[b] = 0; pre_conflict[b] = 0;
        if (vif.cmd inside {CMD_RDA, CMD_WRA}) open[b] = 0;
      end
      default: ;
    endcase
    ap.write(c);
  endfunction

  function void report_phase(uvm_phase phase);
    `uvm_info("DRAMMON", $sformatf("ACT %0d RD %0d RDA %0d WR %0d WRA %0d PRE %0d PREA %0d REF %0d REFpb %0d MRS %0d",
      n_cmd[CMD_ACT], n_cmd[CMD_RD], n_cmd[CMD_RDA], n_cmd[CMD_WR], n_cmd[CMD_WRA], n_cmd[CMD_PRE],
      n_cmd[CMD_PREA], n_cmd[CMD_REF], n_cmd[CMD_REFPB], n_cmd[CMD_MRS]), UVM_LOW)
  endfunction
endclass
