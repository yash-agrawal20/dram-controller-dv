// mc_axi_item.svh: one AXI4 transaction (a read or a write burst), its stimulus knobs and its outcome.
//
// Adapted from the MooresLab bridge's axi_item (AXI4-Lite): added the AXI4 fields (ID, LEN, SIZE, BURST),
// a data and strobe array per beat, and `err`, the way a request breaks the controller's subset (D19).
// The scalar fields are solved by the constraint solver; the data beats are filled in post_randomize.
//
// Location fields (row, bidx, col) are the target in DRAM terms. post_randomize turns them into an
// address with mc_tb_pkg::encode for the address map in `xor_map`, so tests can aim at banks and rows in
// either map. A test that sets `addr` directly sets use_loc = 0.

class mc_axi_item extends uvm_sequence_item;
  // ---------------- request ----------------
  rand axi_kind_e       kind;
  rand logic [ID_W-1:0] id;
  rand axi_err_e        err;
  rand int unsigned     row, bidx, col;
  rand bit              full_strb;      // writes: every byte enabled (else random strobes)
  bit                   use_loc = 1'b1;
  bit                   xor_map = 1'b0;
  axi_addr_t            addr;
  logic [7:0]           len;
  logic [2:0]           size;
  logic [1:0]           burst;
  beat_t                wdata [];
  bstrb_t               wstrb [];

  // ---------------- timing knobs (cycles) ----------------
  rand int unsigned addr_delay;         // before AxVALID
  rand int unsigned w_gap;              // idle cycles before each W beat
  bit               wait_for_response = 1'b0;   // blocking: item_done after the response

  // ---------------- outcome (driver copy for sequences; checkers use the monitor's copy) ----------------
  logic [1:0]       resp;               // BRESP, or the first non-OKAY RRESP (else OKAY)
  beat_t            rdata [$];
  int unsigned      n_rbeats;
  bit               rlast_ok;           // RLAST exactly on beat LEN + 1
  bit               done, aborted;
  longint unsigned  t_addr, t_wlast, t_done, uid;

  constraint c_kind   { kind dist { AXI_RD := 55, AXI_WR := 45 }; }
  constraint c_err    { err == AE_OK; }                    // tests open this up explicitly
  constraint c_loc    { bidx < N_BANKS; row < N_ROWS; col < N_COLS; }   // tests narrow the pool inline
  constraint c_strb   { full_strb dist { 1 := 75, 0 := 25 }; }
  constraint c_delay  { addr_delay dist { 0 := 80, [1:3] := 15, [4:16] := 5 };
                        w_gap dist { 0 := 90, [1:2] := 10 }; }

  `uvm_object_utils(mc_axi_item)
  function new(string name = "mc_axi_item");
    super.new(name);
  endfunction

  function void post_randomize();
    if (use_loc) addr = encode(int'(row), int'(bidx), int'(col), xor_map);
    shape();
  endfunction

  // Sets LEN / SIZE / BURST / address low bits for `err`, and sizes and fills the data beats.
  function void shape();
    len = 8'(AXI_BEATS - 1); size = 3'd3; burst = 2'b01;
    addr[OFFSET_BITS-1:0] = '0;
    addr = addr & ((axi_addr_t'(1) << ADDR_BITS) - 1);
    case (err)
      AE_LEN:   begin len = 8'($urandom_range(0, 15)); if (len == 8'(AXI_BEATS - 1)) len = len + 1; end
      AE_ALIGN: addr = addr | axi_addr_t'(8 * $urandom_range(1, BURST_BYTES / 8 - 1));
      AE_RANGE: addr = addr | (axi_addr_t'($urandom_range(1, 255)) << ADDR_BITS);
      AE_SIZE:  size = 3'($urandom_range(0, 2));
      AE_BURST: burst = ($urandom_range(0, 1) == 0) ? 2'b00 : 2'b10;   // FIXED or WRAP (LEN 3 / 7 is legal WRAP)
      default:  ;
    endcase
    if (kind == AXI_WR) begin
      wdata = new[int'(len) + 1];
      wstrb = new[int'(len) + 1];
      foreach (wdata[k]) begin
        wdata[k] = {$urandom, $urandom};
        wstrb[k] = full_strb ? '1 : bstrb_t'($urandom);
      end
    end
  endfunction

  function bit supported();
    return axi_supported(addr, len, size, burst);
  endfunction

  // The burst image of the data and the byte mask (writes, supported shape only).
  function burst_t data_burst();
    burst_t d = '0;
    for (int k = 0; k < AXI_BEATS && k < wdata.size(); k++) d[k * AXI_DW +: AXI_DW] = wdata[k];
    return d;
  endfunction
  function bmask_t mask_burst();
    bmask_t m = '0;
    for (int k = 0; k < AXI_BEATS && k < wstrb.size(); k++) m[k * (AXI_DW / 8) +: AXI_DW / 8] = wstrb[k];
    return m;
  endfunction
  function burst_t rdata_burst();
    burst_t d = '0;
    for (int k = 0; k < AXI_BEATS && k < rdata.size(); k++) d[k * AXI_DW +: AXI_DW] = rdata[k];
    return d;
  endfunction

  function string convert2string();
    return $sformatf("%s id %0d addr %h len %0d size %0d burst %0d%s resp %0d @%0d..%0d",
                     kind == AXI_RD ? "RD" : "WR", id, addr, len, size, burst,
                     supported() ? "" : " (unsupported)", resp, t_addr, t_done);
  endfunction
endclass
