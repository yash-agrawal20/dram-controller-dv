// addr_map: physical byte address -> {row, bank index, burst column} (spec 3.2 item 1).
//
// Mode 0, RoBaCo:  addr = { row | bg | bank | col | offset }
//   Column bits lowest: a sequential stream stays in one row of one bank (row hits, one bank busy).
// Mode 1, BG-XOR:  addr = { row | col | bank | bg | offset }, then bank index ^= low row bits.
//   Bank-group bits lowest, so consecutive bursts alternate bank groups (tCCD_S instead of tCCD_L)
//   and a sequential stream spreads over all banks. XORing the flat bank index {bg, bank} with the
//   low row bits [D1] spreads strided streams, which would otherwise hit one bank, row after row.
//   The XOR is a bijection (the row is known), so no two addresses alias.
// The offset bits address bytes inside one burst and are ignored (one request = one burst, P2).
// Purely combinational.
module addr_map
  import mc_cfg_pkg::*;
  import mc_pkg::*;
(
  input  logic                    mode,      // CTRL.addr_map
/* verilator lint_off UNUSEDSIGNAL */  // byte-offset bits within a burst are ignored (P2)
  input  logic [ADDR_BITS-1:0]    addr,
  /* verilator lint_on UNUSEDSIGNAL */
  output logic [ROW_BITS-1:0]     row,
  output logic [RIDX_W-1:0]       bidx,
  output logic [COL_BITS-1:0]     col
);
  localparam integer A_W = ADDR_BITS - OFFSET_BITS;   // burst-address bits
  logic [A_W-1:0]    a;
  logic [RIDX_W-1:0] braw;

  assign a = addr[ADDR_BITS-1:OFFSET_BITS];

  always_comb begin
    if (!mode) begin
      col  = a[COL_BITS-1:0];
      braw = RIDX_W'(a >> COL_BITS);                     // {bg, bank}: bank-group bits above bank bits
      row  = ROW_BITS'(a >> (COL_BITS + BANK_IDX_BITS));
      bidx = braw & RIDX_W'(N_BANKS - 1);
    end else begin
      braw = RIDX_W'(a) & RIDX_W'(N_BANKS - 1);          // bg lowest, then bank
      // swap the field order so the flat index stays {bg, bank}: bg was in the lowest bits
      braw = (HAS_BG != 0)
           ? RIDX_W'(((braw & RIDX_W'(N_BG - 1)) << BANK_BITS) | (braw >> BG_BITS))
           : braw;
      col  = COL_BITS'(a >> BANK_IDX_BITS);
      row  = ROW_BITS'(a >> (BANK_IDX_BITS + COL_BITS));
      bidx = (braw ^ RIDX_W'(row)) & RIDX_W'(N_BANKS - 1);   // [D1]
    end
  end
endmodule
