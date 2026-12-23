// rd_return: collects read data from the DRAM and returns it tagged with its ID (spec 3.2 item 7).
//
// Each RD/RDA pushes its ID into the in-flight FIFO. The DRAM returns bursts in RD order, CL
// cycles after each RD (rule D01), as BURST_CLK beats with rvalid set. A complete burst is paired
// with the oldest in-flight ID and moved to the response FIFO.
// [D9] Credits: a RD may issue only while in-flight + buffered responses < RFD (`can_issue`), so
// data the DRAM sends always has a place; a stalled response port costs bandwidth, never data.
// Same-ID order (P5) holds because the scheduler never issues a RD ahead of an older RD of its ID,
// and the DRAM returns data in RD order.
module rd_return
  import mc_cfg_pkg::*;
  import mc_pkg::*;
#(
  parameter int unsigned RFD = 8
) (
  input  logic                clk,
  input  logic                rst_n,
  input  logic                push,          // a RD/RDA issued this cycle
  input  logic [ID_W-1:0]     push_id,
  output logic                can_issue,
  input  logic                dram_rvalid,
  input  logic [DATA_W-1:0]   dram_rdata,
  output logic                rsp_valid,
  input  logic                rsp_ready,
  output logic [ID_W-1:0]     rsp_id,
  output logic [BURST_W-1:0]  rsp_data,
  output logic                orphan         // sticky: read data with no RD in flight (never)
);
  localparam integer PW = $clog2(RFD);
  localparam integer BW = (BURST_CLK > 1) ? $clog2(BURST_CLK) : 1;

  // in-flight IDs
  logic [ID_W-1:0] q_id [RFD];
  logic [PW-1:0]   qw, qr;
  logic [PW:0]     qcnt;
  // burst being assembled
  logic [BURST_W-1:0] asm_data;
  logic [BW-1:0]      beat;
  logic               burst_done;
  // responses
  logic [ID_W-1:0]    r_id   [RFD];
  logic [BURST_W-1:0] r_data [RFD];
  logic [PW-1:0]      rw, rr;
  logic [PW:0]        rcnt;
  logic               rpop;

  assign burst_done = dram_rvalid && (beat == BW'(BURST_CLK - 1)) && (qcnt != 0);
  assign rpop       = rsp_valid && rsp_ready;
  assign can_issue  = ((qcnt + rcnt) < (PW + 1)'(RFD));

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      qw <= '0; qr <= '0; qcnt <= '0; beat <= '0;
      rw <= '0; rr <= '0; rcnt <= '0; orphan <= 1'b0;
    end else begin
      if (push && can_issue) qw <= (qw == PW'(RFD - 1)) ? '0 : qw + 1'b1;
      if (dram_rvalid) begin
        if (qcnt == 0) orphan <= 1'b1;
        beat <= (beat == BW'(BURST_CLK - 1)) ? '0 : beat + 1'b1;
      end
      if (burst_done) begin
        qr <= (qr == PW'(RFD - 1)) ? '0 : qr + 1'b1;
        rw <= (rw == PW'(RFD - 1)) ? '0 : rw + 1'b1;
      end
      if (rpop) rr <= (rr == PW'(RFD - 1)) ? '0 : rr + 1'b1;
      qcnt <= qcnt + (PW + 1)'(push && can_issue) - (PW + 1)'(burst_done);
      rcnt <= rcnt + (PW + 1)'(burst_done) - (PW + 1)'(rpop);
    end
  end

  always_ff @(posedge clk) begin               // payload needs no reset: counts qualify it
    if (push && can_issue) q_id[qw] <= push_id;
    if (dram_rvalid) asm_data[32'(beat) * DATA_W +: DATA_W] <= dram_rdata;
    if (burst_done) begin
      r_id[rw]   <= q_id[qr];
      r_data[rw] <= burst_assembled();
    end
  end

  // The last beat arrives in the same cycle the burst completes: merge it in directly.
  function automatic logic [BURST_W-1:0] burst_assembled();
    logic [BURST_W-1:0] d;
    d = asm_data;
    d[(BURST_CLK - 1) * DATA_W +: DATA_W] = dram_rdata;
    return d;
  endfunction

  assign rsp_valid = (rcnt != 0);
  assign rsp_id    = r_id[rr];
  assign rsp_data  = r_data[rr];
endmodule
