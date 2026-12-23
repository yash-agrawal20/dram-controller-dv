// Smoke design for formal/smoke/smoke.sby: a saturating down/up counter like the timing tracker's.
module sat_counter (
  input  logic clk,
  input  logic rst_n,
  input  logic load,      // load the limit (like a command that starts a timing window)
  output logic busy
);
  localparam logic [3:0] LIMIT = 4'd9;
  logic [3:0] cnt;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n)        cnt <= '0;
    else if (load)     cnt <= LIMIT;
    else if (cnt != 0) cnt <= cnt - 4'd1;
  end
  assign busy = (cnt != 0);

`ifdef FORMAL
  logic f_past_valid = 1'b0;
  always_ff @(posedge clk) f_past_valid <= 1'b1;
  always_comb if (!f_past_valid) assume (!rst_n);
  always_comb assert (cnt <= LIMIT);                                   // the helper-invariant style
  always_ff @(posedge clk) if (f_past_valid && rst_n && $past(rst_n) && !$past(load) && $past(cnt) != 0)
    assert (cnt == $past(cnt) - 4'd1);                                 // counts down by one
  always_comb cover (rst_n && cnt == LIMIT);
`endif
endmodule
