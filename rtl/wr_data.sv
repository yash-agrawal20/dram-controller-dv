// wr_data: drives write data on the DRAM data bus CWL cycles after each WR/WRA (rule D02).
//
// Each WR pushes {data, mask, due = now + CWL} into a small FIFO. The head is sent as BURST_CLK
// beats of DATA_W bits (2 x DQ per clock, DDR), lowest beat first: beat 0 on its due cycle, then
// one beat per cycle. The order of bursts on the bus equals the order of WR commands, so a FIFO
// is enough.
// [D9] The FIFO is WFD deep; the scheduler issues a WR only while `can_accept` is set, so a
// programmed CWL longer than the FIFO covers costs bandwidth, never data.
module wr_data
  import mc_cfg_pkg::*;
  import mc_pkg::*;
#(
  parameter int unsigned WFD = WFD_DEPTH
) (
  input  logic                    clk,
  input  logic                    rst_n,
/* verilator lint_off UNUSEDSIGNAL */  // only CWL is used here
  input  timing_t                 tim,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic                    push,        // a WR/WRA issued this cycle
  input  logic [BURST_W-1:0]      push_data,
  input  logic [BURST_BYTES-1:0]  push_mask,
  output logic                    can_accept,
  output logic                    dram_wvalid,
  output logic [DATA_W-1:0]       dram_wdata,
  output logic [DATA_W/8-1:0]     dram_wmask,  // 1 = byte written
  output logic                    empty,       // nothing queued or being sent
  output logic                    late         // sticky: a burst started after its due cycle (never)
);
  localparam integer PW = $clog2(WFD);
  localparam integer BW = (BURST_CLK > 1) ? $clog2(BURST_CLK) : 1;
  localparam integer MW = DATA_W / 8;

  logic [BURST_W-1:0]     f_data [WFD];
  logic [BURST_BYTES-1:0] f_mask [WFD];
  logic [WAIT_W-1:0]      f_due  [WFD];
  logic [PW-1:0]          wp, rp;
  logic [PW:0]            cnt;
  logic [WAIT_W-1:0]      now, diff;
  logic                   active, start, pop, acc;
  logic [BW-1:0]          beat, cur;

  assign acc        = push && can_accept;
  assign can_accept = (cnt < (PW + 1)'(WFD));
  assign diff       = now - f_due[rp];
  assign start      = !active && (cnt != 0) && !diff[WAIT_W-1];         // due cycle reached (or passed)
  assign cur        = start ? '0 : beat;
  assign pop        = (start || active) && (cur == BW'(BURST_CLK - 1));

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      wp <= '0; rp <= '0; cnt <= '0; now <= '0; active <= 1'b0; beat <= '0; late <= 1'b0;
    end else begin
      now <= now + 1'b1;
      if (acc) wp <= (wp == PW'(WFD - 1)) ? '0 : wp + 1'b1;
      if (start && diff != 0) late <= 1'b1;
      if (pop) begin
        active <= 1'b0;
        beat   <= '0;
        rp     <= (rp == PW'(WFD - 1)) ? '0 : rp + 1'b1;
      end else if (start || active) begin
        active <= 1'b1;
        beat   <= cur + 1'b1;
      end
      cnt <= cnt + (PW + 1)'(acc) - (PW + 1)'(pop);
    end
  end

  always_ff @(posedge clk)                    // payload needs no reset: cnt qualifies it
    if (acc) begin
      f_data[wp] <= push_data;
      f_mask[wp] <= push_mask;
      f_due[wp]  <= now + WAIT_W'(tim.cwl);
    end

  assign empty       = (cnt == 0);
  assign dram_wvalid = start || active;
  assign dram_wdata  = dram_wvalid ? f_data[rp][32'(cur) * DATA_W +: DATA_W] : '0;
  assign dram_wmask  = dram_wvalid ? f_mask[rp][32'(cur) * MW +: MW] : '0;
endmodule
