// mc_tb_pkg: definitions shared by every package of the UVM testbench.
//
// Nothing here is copied from the RTL: the address map and the AXI subset are written again from the
// documents (docs/rtl_design.md D1 and D19), so the scoreboard's predictions are independent of the RTL's
// own decode.
`ifndef UVM_MACROS_SVH
  `include "uvm_macros.svh"
`endif

package mc_tb_pkg;
  import uvm_pkg::*;
  import mc_cfg_pkg::*;
  import mc_pkg::*;

  localparam realtime CLK_PERIOD = 10ns;
  localparam int      NID        = 1 << ID_W;
  localparam int      A_BITS     = ADDR_BITS - OFFSET_BITS;    // burst-address bits

  typedef logic [AXI_ADDR_W-1:0]  axi_addr_t;
  typedef logic [AXI_DW-1:0]      beat_t;
  typedef logic [AXI_DW/8-1:0]    bstrb_t;
  typedef logic [BURST_W-1:0]     burst_t;
  typedef logic [BURST_BYTES-1:0] bmask_t;

  typedef virtual mc_axi_if   axi_vif_t;
  typedef virtual mc_apb_if   apb_vif_t;
  typedef virtual mc_dram_if  dram_vif_t;
  typedef virtual mc_probe_if probe_vif_t;

  typedef enum { AXI_RD, AXI_WR } axi_kind_e;
  // How a request breaks the subset (D19). AE_OK is a supported request.
  typedef enum { AE_OK, AE_LEN, AE_ALIGN, AE_RANGE, AE_SIZE, AE_BURST } axi_err_e;

  // Rising edge k of the clock is cycle k (tb_top: first rising edge at CLK_PERIOD / 2).
  function automatic longint unsigned cycle_now();
    return longint'($realtime / CLK_PERIOD);
  endfunction

  // D19: INCR, 64-bit beats, exactly one DRAM burst, aligned to it, below 2^ADDR_BITS.
  function automatic bit axi_supported(axi_addr_t a, logic [7:0] len, logic [2:0] size, logic [1:0] burst);
    return burst == 2'b01 && size == 3'd3 && len == 8'(AXI_BEATS - 1)
        && a[OFFSET_BITS-1:0] == '0 && (a >> ADDR_BITS) == '0;
  endfunction

  // A request's DRAM location, flat bank index {bg, bank} as on the command bus.
  typedef struct packed {
    logic [ROW_BITS-1:0] row;
    logic [7:0]          bidx;
    logic [COL_BITS-1:0] col;
  } dloc_t;

  function automatic int bidx_of(int bg, int bank);
    return (HAS_BG != 0) ? (bg << BANK_BITS) | bank : bank;
  endfunction

  // Physical address -> location (docs/rtl_design.md D1, written from the document, not the RTL).
  //   RoBaCo:  {row | bg | bank | col | offset}
  //   BG-XOR:  {row | col | bank | bg | offset}, then flat bank index ^= low row bits
  function automatic dloc_t decode(axi_addr_t addr, bit xor_map);
    dloc_t  l;
    longint a, low;
    int     bg, bank;
    a = longint'(addr >> OFFSET_BITS) & ((longint'(1) << A_BITS) - 1);
    if (!xor_map) begin
      l.col  = COL_BITS'(a);
      l.bidx = 8'((a >> COL_BITS) & (N_BANKS - 1));
      l.row  = ROW_BITS'(a >> (COL_BITS + BANK_IDX_BITS));
    end else begin
      low    = a & (N_BANKS - 1);
      bg     = (HAS_BG != 0) ? int'(low & (N_BG - 1)) : 0;
      bank   = (HAS_BG != 0) ? int'(low >> BG_BITS) : int'(low);
      l.col  = COL_BITS'(a >> BANK_IDX_BITS);
      l.row  = ROW_BITS'(a >> (BANK_IDX_BITS + COL_BITS));
      l.bidx = 8'((bidx_of(bg, bank) ^ int'(l.row)) & (N_BANKS - 1));
    end
    return l;
  endfunction

  // Location -> physical address (inverse of decode), so tests can aim at a bank and row in either map.
  function automatic axi_addr_t encode(int row, int bidx, int col, bit xor_map);
    longint a;
    int     braw, bg, bank;
    if (!xor_map) begin
      a = (longint'(row) << (COL_BITS + BANK_IDX_BITS)) | (longint'(bidx) << COL_BITS) | longint'(col);
    end else begin
      braw = (bidx ^ row) & (N_BANKS - 1);
      bg   = (HAS_BG != 0) ? braw >> BANK_BITS : 0;
      bank = braw & (N_BANK_PER_BG - 1);
      a = (longint'(row) << (COL_BITS + BANK_IDX_BITS)) | (longint'(col) << BANK_IDX_BITS)
        | ((HAS_BG != 0) ? longint'((bank << BG_BITS) | bg) : longint'(bank));
    end
    return axi_addr_t'(a << OFFSET_BITS);
  endfunction

  function automatic int bg_of_bidx(int b);
    return (HAS_BG != 0) ? b >> BANK_BITS : 0;
  endfunction

  localparam int N_ROWS = 1 << ROW_BITS;
  localparam int N_COLS = 1 << COL_BITS;
endpackage
