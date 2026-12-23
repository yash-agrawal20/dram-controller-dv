// req_queue: QDEPTH-entry request queue (spec 3.2 item 2). One instance holds reads, one holds
// writes (the write instance stores the burst data; Stage 4 adds watermarks and RAW forwarding).
//
// Entries live in slots and may leave in any order (FR-FCFS picks any entry). Order is kept by
// the arrival sequence number in each entry, assigned by the front end from one counter shared by
// both queues [D4]. Two entries are compared with seq_older() (modular compare): correct while
// fewer than 2^(SEQ_W-1) = 64 requests are queued, and at most 2 x QDEPTH = 32 can be.
// Saturating age counters would tie after 2^16 cycles and could reorder two reads of one ID (P5);
// the sequence number cannot. A separate saturating `wait_cnt` per entry measures time in the
// queue, for the starvation cap (Stage 4).
module req_queue
  import mc_cfg_pkg::*;
  import mc_pkg::*;
#(
  parameter bit WITH_DATA = 1'b0
) (
  input  logic                    clk,
  input  logic                    rst_n,
  // enqueue
  input  logic                    enq_valid,
  output logic                    enq_ready,
  input  req_t                    enq_req,
  input  logic [BURST_W-1:0]      enq_data,
  input  logic [BURST_BYTES-1:0]  enq_mask,
  // dequeue (by slot index, when the request's CAS issues)
  input  logic                    deq_valid,
  input  logic [QIDX_W-1:0]       deq_idx,
  // contents
  output logic [QDEPTH-1:0]       valid,
  output req_t                    entry    [QDEPTH],
  output logic [15:0]             wait_cnt [QDEPTH],
  output logic [QIDX_W:0]         count,
  // data read port
  input  logic [QIDX_W-1:0]       rd_idx,
  output logic [BURST_W-1:0]      rd_data,
  output logic [BURST_BYTES-1:0]  rd_mask
);
  logic [QIDX_W-1:0] free_idx;
  logic              has_free;

  always_comb begin
    has_free = 1'b0;
    free_idx = '0;
    for (int i = QDEPTH - 1; i >= 0; i--)
      if (!valid[i]) begin has_free = 1'b1; free_idx = QIDX_W'(i); end
  end
  assign enq_ready = has_free;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      valid <= '0;
      for (int i = 0; i < QDEPTH; i++) begin
        entry[i]    <= '0;
        wait_cnt[i] <= '0;
      end
    end else begin
      for (int i = 0; i < QDEPTH; i++)
        if (valid[i] && wait_cnt[i] != 16'hFFFF) wait_cnt[i] <= wait_cnt[i] + 1'b1;
      if (deq_valid) valid[deq_idx] <= 1'b0;
      if (enq_valid && has_free) begin
        valid[free_idx]    <= 1'b1;
        entry[free_idx]    <= enq_req;
        wait_cnt[free_idx] <= '0;
      end
    end
  end

  always_comb begin
    count = '0;
    for (int i = 0; i < QDEPTH; i++) count = count + (QIDX_W + 1)'(valid[i]);
  end

  generate
    if (WITH_DATA) begin : g_data
      logic [BURST_W-1:0]     data [QDEPTH];
      logic [BURST_BYTES-1:0] mask [QDEPTH];
      always_ff @(posedge clk)                 // data needs no reset: valid[] qualifies it
        if (enq_valid && has_free) begin
          data[free_idx] <= enq_data;
          mask[free_idx] <= enq_mask;
        end
      assign rd_data = data[rd_idx];
      assign rd_mask = mask[rd_idx];
    end else begin : g_nodata
      assign rd_data = '0;
      assign rd_mask = '0;
      // enq_data / enq_mask / rd_idx are unused in the read queue
      logic unused;
      assign unused = ^{enq_data, enq_mask, rd_idx};
    end
  endgenerate
endmodule
