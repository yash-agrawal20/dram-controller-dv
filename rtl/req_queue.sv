// req_queue: QDEPTH-entry request queue (spec 3.2 item 2). One instance holds reads, one holds
// writes: the write instance is the write buffer and stores each burst's data and byte mask (P6).
//
// Entries live in slots and may leave in any order (FR-FCFS picks any entry). Arrival order across
// both queues is kept by age_matrix [D4], which needs the slot each request enters (`enq_idx`).
// A saturating `wait_cnt` per entry measures time in the queue, for the starvation cap [D14].
//
// Per entry, two sticky flags record how the request found its bank [D20]: `miss` once its next command
// was an ACT, `conflict` once it was a PRE. They classify the request when its CAS issues.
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
  output logic [QIDX_W-1:0]       enq_idx,      // the slot a request enters this cycle
  input  logic [BURST_W-1:0]      enq_data,
  input  logic [BURST_BYTES-1:0]  enq_mask,
  // dequeue (by slot index, when the request's CAS issues or it completes without DRAM)
  input  logic                    deq_valid,
  input  logic [QIDX_W-1:0]       deq_idx,
  // classification marks from the scheduler [D20]
  input  logic [QDEPTH-1:0]       mark_miss,
  input  logic [QDEPTH-1:0]       mark_conflict,
  // contents
  output logic [QDEPTH-1:0]       valid,
  output req_t                    entry    [QDEPTH],
  output logic [15:0]             wait_cnt [QDEPTH],
  output logic [QDEPTH-1:0]       full,         // every byte of the burst is written (write buffer)
  output logic [QDEPTH-1:0]       miss,
  output logic [QDEPTH-1:0]       conflict,
  output logic [QIDX_W:0]         count,
  // data read ports: the WR being issued, and the forwarding source [D16]
  input  logic [QIDX_W-1:0]       rd_idx,
  output logic [BURST_W-1:0]      rd_data,
  output logic [BURST_BYTES-1:0]  rd_mask,
  input  logic [QIDX_W-1:0]       rd2_idx,
  output logic [BURST_W-1:0]      rd2_data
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
  assign enq_idx   = free_idx;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      valid    <= '0;
      full     <= '0;
      miss     <= '0;
      conflict <= '0;
      for (int i = 0; i < QDEPTH; i++) begin
        entry[i]    <= '0;
        wait_cnt[i] <= '0;
      end
    end else begin
      for (int i = 0; i < QDEPTH; i++) begin
        if (valid[i] && wait_cnt[i] != 16'hFFFF) wait_cnt[i] <= wait_cnt[i] + 1'b1;   // max 0xFFFF
        if (valid[i] && mark_miss[i])     miss[i]     <= 1'b1;
        if (valid[i] && mark_conflict[i]) conflict[i] <= 1'b1;
      end
      if (deq_valid) valid[deq_idx] <= 1'b0;
      if (enq_valid && has_free) begin
        valid[free_idx]    <= 1'b1;
        entry[free_idx]    <= enq_req;
        wait_cnt[free_idx] <= '0;
        full[free_idx]     <= WITH_DATA && (&enq_mask);
        miss[free_idx]     <= 1'b0;
        conflict[free_idx] <= 1'b0;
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
      assign rd_data  = data[rd_idx];
      assign rd_mask  = mask[rd_idx];
      assign rd2_data = data[rd2_idx];
    end else begin : g_nodata
      assign rd_data  = '0;
      assign rd_mask  = '0;
      assign rd2_data = '0;
      // enq_data / enq_mask / rd_idx / rd2_idx are unused in the read queue
      logic unused;
      assign unused = ^{enq_data, enq_mask, rd_idx, rd2_idx};
    end
  endgenerate
endmodule
