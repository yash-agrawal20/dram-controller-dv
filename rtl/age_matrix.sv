// age_matrix: exact arrival order of the queued requests [D4].
//
// One bit per ordered pair of slots: older[i][k] = 1 when the request in slot i arrived before the one in
// slot k. Slots 0..QDEPTH-1 are the read queue, QDEPTH..2*QDEPTH-1 the write buffer. When a request
// enters slot j, row j is cleared (it is younger than everything) and column j is set for every slot that
// holds a request (they are all older). A read and a write entering in the same cycle: the read is older.
// Bits of an empty slot are meaningless; every user masks them with the slot's valid bit.
//
// Why not sequence numbers: a modular compare of n-bit numbers is only right while fewer than 2^(n-1)
// requests ARRIVE during the life of the oldest queued one, and a starved request sees an unbounded
// number of arrivals (cap off) or about 2 per cycle for the whole cap (cap on). The 7-bit version broke
// the starvation test (docs/bug_log.md, BUG-001). The matrix is exact for any waiting time.
module age_matrix
  import mc_cfg_pkg::*;
  import mc_pkg::*;
#(
  parameter int unsigned N = 2 * QDEPTH
) (
  input  logic                 clk,
  input  logic                 rst_n,
  input  logic [N-1:0]         valid,     // slots holding a request this cycle
  input  logic                 enq_a,     // a request enters slot idx_a (the read: older of the two)
  input  logic [$clog2(N)-1:0] idx_a,
  input  logic                 enq_b,     // a request enters slot idx_b
  input  logic [$clog2(N)-1:0] idx_b,
  output logic [N-1:0]         older [N]
);
  logic [N-1:0] nxt [N];

  always_comb begin
    nxt = older;
    if (enq_a)
      for (int k = 0; k < N; k++) begin
        nxt[k][idx_a] = valid[k];
        nxt[idx_a][k] = 1'b0;
      end
    if (enq_b)
      for (int k = 0; k < N; k++) begin
        nxt[k][idx_b] = valid[k] || (enq_a && k == int'(idx_a));
        nxt[idx_b][k] = 1'b0;
      end
  end

  always_ff @(posedge clk or negedge rst_n)
    if (!rst_n) for (int i = 0; i < N; i++) older[i] <= '0;
    else        older <= nxt;
endmodule
