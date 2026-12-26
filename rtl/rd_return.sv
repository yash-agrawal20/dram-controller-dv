// rd_return: collects read data and returns it tagged with its ID (spec 3.2 item 7).
//
// Every read leaves the read queue through this block, in the order the scheduler releases it:
//   - a DRAM read (RD/RDA) pushes an in-flight entry; the DRAM returns its burst CL cycles later (rule
//     D01) as BURST_CLK beats, and a complete burst finishes the oldest in-flight entry;
//   - a virtual read, a read forwarded from the write buffer (with its data) or an unsupported read
//     (SLVERR), pushes an entry that finishes as soon as it is the oldest [D16].
// Finished entries move to the response FIFO in in-flight order. The scheduler releases two reads of one
// ID in arrival order (P5), and both kinds share one FIFO, so same-ID order holds for all of them.
//
// A virtual entry never waits behind DRAM data for a younger read: each push takes a scheduler cycle, and
// the DRAM data of a later RD arrives at least BURST_CLK >= 2 cycles after the earlier burst ends, so the
// virtual entries ahead of it finish first (one per cycle). `orphan` (sticky) flags DRAM data arriving
// with no DRAM read at the head of the FIFO: it never sets.
// [D9] Credits: a read may be released only while in-flight + buffered responses < RFD (`can_issue`),
// so data the DRAM sends always has a place; a stalled response port costs bandwidth, never data.
// Stage 9 sensitivity build only: +define+MC_RFD=<n> changes the credit count (default 8).
`ifndef MC_RFD
`define MC_RFD 8
`endif
module rd_return
  import mc_cfg_pkg::*;
  import mc_pkg::*;
#(
  parameter int unsigned RFD = `MC_RFD
) (
  input  logic                clk,
  input  logic                rst_n,
  input  logic                push,          // a RD/RDA issued this cycle
  input  logic                push_virt,     // a forwarded or unsupported read released this cycle
  input  logic                push_err,      // ... unsupported (SLVERR)
  input  logic [7:0]          push_len,      // ... its ARLEN
  input  logic [BURST_W-1:0]  push_data,     // ... forwarded data
  input  logic [ID_W-1:0]     push_id,
  output logic                can_issue,
  input  logic                dram_rvalid,
  input  logic [DATA_W-1:0]   dram_rdata,
  output logic                rsp_valid,
  input  logic                rsp_ready,
  output logic [ID_W-1:0]     rsp_id,
  output logic                rsp_err,
  output logic [7:0]          rsp_len,
  output logic [BURST_W-1:0]  rsp_data,
  output logic                orphan
);
  localparam integer PW = $clog2(RFD);
  localparam integer BW = (BURST_CLK > 1) ? $clog2(BURST_CLK) : 1;

  // in-flight entries
  logic [ID_W-1:0]    q_id   [RFD];
  logic               q_virt [RFD];
  logic               q_err  [RFD];
  logic [7:0]         q_len  [RFD];
  logic [BURST_W-1:0] q_data [RFD];
  logic [PW-1:0]      qw, qr;
  logic [PW:0]        qcnt;              // max RFD
  logic [PW:0]        dcnt;              // DRAM reads among them, max RFD
  // burst being assembled
  logic [BURST_W-1:0] asm_data;
  logic [BW-1:0]      beat;
  logic               head_dram, burst_done, virt_done, done;
  // responses
  logic [ID_W-1:0]    r_id   [RFD];
  logic               r_err  [RFD];
  logic [7:0]         r_len  [RFD];
  logic [BURST_W-1:0] r_data [RFD];
  logic [PW-1:0]      rw, rr;
  logic [PW:0]        rcnt;              // max RFD; qcnt + rcnt <= RFD
  logic               rpop, pushed;

  assign pushed     = (push || push_virt) && can_issue;
  assign head_dram  = (qcnt != 0) && !q_virt[qr];
  assign burst_done = dram_rvalid && (beat == BW'(BURST_CLK - 1)) && head_dram;
  assign virt_done  = (qcnt != 0) && q_virt[qr];
  assign done       = burst_done || virt_done;
  assign rpop       = rsp_valid && rsp_ready;
  assign can_issue  = ((qcnt + rcnt) < (PW + 1)'(RFD));

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      qw <= '0; qr <= '0; qcnt <= '0; dcnt <= '0; beat <= '0;
      rw <= '0; rr <= '0; rcnt <= '0; orphan <= 1'b0;
      for (int i = 0; i < RFD; i++) q_virt[i] <= 1'b0;
    end else begin
      if (pushed) begin
        qw         <= (qw == PW'(RFD - 1)) ? '0 : qw + 1'b1;
        q_virt[qw] <= push_virt;
      end
      if (dram_rvalid) begin
        // data with no DRAM read in flight, or a burst ending while a virtual read is the oldest
        if (dcnt == 0 || (beat == BW'(BURST_CLK - 1) && !head_dram)) orphan <= 1'b1;
        beat <= (beat == BW'(BURST_CLK - 1)) ? '0 : beat + 1'b1;
      end
      if (done) begin
        qr <= (qr == PW'(RFD - 1)) ? '0 : qr + 1'b1;
        rw <= (rw == PW'(RFD - 1)) ? '0 : rw + 1'b1;
      end
      if (rpop) rr <= (rr == PW'(RFD - 1)) ? '0 : rr + 1'b1;
      qcnt <= qcnt + (PW + 1)'(pushed) - (PW + 1)'(done);
      dcnt <= dcnt + (PW + 1)'(push && can_issue && !push_virt) - (PW + 1)'(burst_done);
      rcnt <= rcnt + (PW + 1)'(done) - (PW + 1)'(rpop);
    end
  end

  always_ff @(posedge clk) begin               // payload needs no reset: counts qualify it
    if (pushed) begin
      q_id[qw]   <= push_id;
      q_err[qw]  <= push_virt && push_err;
      q_len[qw]  <= push_virt ? push_len : 8'(RD_LEN);
      q_data[qw] <= (push_virt && !push_err) ? push_data : '0;
    end
    if (dram_rvalid) asm_data[32'(beat) * DATA_W +: DATA_W] <= dram_rdata;
    if (done) begin
      r_id[rw]   <= q_id[qr];
      r_err[rw]  <= q_err[qr];
      r_len[rw]  <= q_len[qr];
      r_data[rw] <= virt_done ? q_data[qr] : burst_assembled();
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
  assign rsp_err   = r_err[rr];
  assign rsp_len   = r_len[rr];
  assign rsp_data  = r_data[rr];
endmodule
