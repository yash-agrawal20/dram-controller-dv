// Stage 1 smoke test: the generated profile package compiles in Verilator and Yosys for every
// profile, and prints its values so scripts/smoke.sh can compare them with cfg/generated/*.json.
module cfg_smoke (
  input  logic       clk,
  output logic [7:0] probe
);
  import mc_cfg_pkg::*;
  // Widths built from package values, the way the RTL will use them.
  logic [ROW_BITS-1:0]            row;
  logic [BANK_IDX_BITS-1:0]       bank;
  logic [TW_WIDE-1:0]             trefi;
  always_ff @(posedge clk) begin
    row   <= '0;
    bank  <= '0;
    trefi <= TREFI_DEF[TW_WIDE-1:0];
  end
  assign probe = trefi[15:8] ^ trefi[7:0] ^ {{(8-1){1'b0}}, ^row} ^ {{(8-1){1'b0}}, ^bank};
`ifndef SYNTHESIS
`ifndef MC_NO_CFG_PRINT   // set by the UVM smoke test, which reuses this module as its DUT
  initial begin
    $display("CFG PROFILE_ID=%0d N_BANKS=%0d N_BG=%0d BL=%0d BURST_CLK=%0d ADDR_BITS=%0d AXI_BEATS=%0d",
             PROFILE_ID, N_BANKS, N_BG, BL, BURST_CLK, ADDR_BITS, AXI_BEATS);
    $display("CFG CL=%0d CWL=%0d tRCD_RD=%0d tRCD_WR=%0d tRP=%0d tRPab=%0d tRAS=%0d tRC=%0d",
             CL_DEF, CWL_DEF, TRCD_RD_DEF, TRCD_WR_DEF, TRP_DEF, TRPAB_DEF, TRAS_DEF, TRC_DEF);
    $display("CFG tRRD_S=%0d tRRD_L=%0d tFAW=%0d tCCD_S=%0d tCCD_L=%0d tWTR_S=%0d tWTR_L=%0d tRTW=%0d",
             TRRD_S_DEF, TRRD_L_DEF, TFAW_DEF, TCCD_S_DEF, TCCD_L_DEF, TWTR_S_DEF, TWTR_L_DEF, TRTW_DEF);
    $display("CFG tRTP=%0d tWR=%0d tRFC=%0d tREFI=%0d tRFCpb=%0d tREFIpb=%0d",
             TRTP_DEF, TWR_DEF, TRFC_DEF, TREFI_DEF, TRFCPB_DEF, TREFIPB_DEF);
    $finish;
  end
`endif
`endif
endmodule
