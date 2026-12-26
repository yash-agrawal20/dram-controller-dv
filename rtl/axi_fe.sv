// axi_fe: AXI4 slave front end, the subset of spec 3.1 [D19].
//
// Supported: INCR bursts that are exactly one DRAM burst (ARLEN/AWLEN = AXI_BEATS - 1, 64-bit beats
// (SIZE = 3), address aligned to the burst, address below 2^ADDR_BITS), 4-bit IDs, many outstanding
// transactions. Anything else gets a SLVERR response with the full number of beats, and the controller
// does not touch the DRAM for it.
//
// Reads: an AR goes straight into the read queue (arready = the queue has room). An unsupported read is
// queued too, marked `err`, and answered in its turn, so it keeps its place among the reads of its ID.
// The R serializer sends each response as ARLEN + 1 beats, back to back.
//
// Writes are posted (P6): B is returned once the write is in the write buffer. AW requests wait in a
// 2-entry queue. W beats belong to the oldest AW (AXI4 has no write interleaving) and are assembled into
// one burst, which moves to a hold register and from there into the write buffer. An unsupported write
// goes through the hold register as well, without data, so every B (OKAY or SLVERR) leaves in AW order
// and same-ID write responses stay in order. WLAST is not used: the beat count comes from AWLEN.
// At most B_DEPTH writes are between AW and B, so the B FIFO never overflows.
//
// RRESP / BRESP: 2'b00 OKAY, 2'b10 SLVERR.
module axi_fe
  import mc_cfg_pkg::*;
  import mc_pkg::*;
#(
  parameter int unsigned B_DEPTH = 4
) (
  input  logic                    clk,
  input  logic                    rst_n,
  // AXI4 slave: read address
  input  logic                    s_arvalid,
  output logic                    s_arready,
  input  logic [ID_W-1:0]         s_arid,
  input  logic [AXI_ADDR_W-1:0]   s_araddr,
  input  logic [7:0]              s_arlen,
  input  logic [2:0]              s_arsize,
  input  logic [1:0]              s_arburst,
  // read data
  output logic                    s_rvalid,
  input  logic                    s_rready,
  output logic [ID_W-1:0]         s_rid,
  output logic [AXI_DW-1:0]       s_rdata,
  output logic [1:0]              s_rresp,
  output logic                    s_rlast,
  // write address
  input  logic                    s_awvalid,
  output logic                    s_awready,
  input  logic [ID_W-1:0]         s_awid,
  input  logic [AXI_ADDR_W-1:0]   s_awaddr,
  input  logic [7:0]              s_awlen,
  input  logic [2:0]              s_awsize,
  input  logic [1:0]              s_awburst,
  // write data
  input  logic                    s_wvalid,
  output logic                    s_wready,
  input  logic [AXI_DW-1:0]       s_wdata,
  input  logic [AXI_DW/8-1:0]     s_wstrb,
/* verilator lint_off UNUSEDSIGNAL */  // the beat count comes from AWLEN
  input  logic                    s_wlast,
  /* verilator lint_on UNUSEDSIGNAL */
  // write response
  output logic                    s_bvalid,
  input  logic                    s_bready,
  output logic [ID_W-1:0]         s_bid,
  output logic [1:0]              s_bresp,
  // core: requests
  output logic                    rd_req_valid,
  input  logic                    rd_req_ready,
  output logic [ID_W-1:0]         rd_req_id,
  output logic [ADDR_BITS-1:0]    rd_req_addr,
  output logic                    rd_req_err,
  output logic [7:0]              rd_req_len,
  output logic                    wr_req_valid,
  input  logic                    wr_req_ready,
  output logic [ID_W-1:0]         wr_req_id,
  output logic [ADDR_BITS-1:0]    wr_req_addr,
  output logic [BURST_W-1:0]      wr_req_data,
  output logic [BURST_BYTES-1:0]  wr_req_mask,
  // core: read responses
  input  logic                    rsp_valid,
  output logic                    rsp_ready,
  input  logic [ID_W-1:0]         rsp_id,
  input  logic                    rsp_err,
  input  logic [7:0]              rsp_len,
  input  logic [BURST_W-1:0]      rsp_data,
  // status
  output logic                    fe_idle,
  output logic                    ev_rd,         // a supported read accepted (RD_COUNT)
  output logic                    ev_wr,         // a supported write accepted into the write buffer (WR_COUNT)
  output logic [7:0]              rd_open        // reads between AR and the last R beat (latency sum)
);
  localparam logic [1:0] RESP_OKAY = 2'b00, RESP_SLVERR = 2'b10;
  localparam logic [1:0] BURST_INCR = 2'b01;

  /* verilator lint_off UNUSEDSIGNAL */  // only the offset bits and the bits above ADDR_BITS are checked
  function automatic logic unsupported(input logic [AXI_ADDR_W-1:0] a, input logic [7:0] len,
                                       input logic [2:0] size, input logic [1:0] burst);
    return (len != 8'(RD_LEN)) || (size != 3'($clog2(AXI_DATA_BYTES))) || (burst != BURST_INCR)
        || (a[OFFSET_BITS-1:0] != '0) || (a[AXI_ADDR_W-1:ADDR_BITS] != '0);
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // ---------------- reads ----------------
  assign rd_req_valid = s_arvalid;
  assign s_arready    = rd_req_ready;
  assign rd_req_id    = s_arid;
  assign rd_req_addr  = s_araddr[ADDR_BITS-1:0];
  assign rd_req_err   = unsupported(s_araddr, s_arlen, s_arsize, s_arburst);
  assign rd_req_len   = s_arlen;
  assign ev_rd        = s_arvalid && s_arready && !rd_req_err;

  // R serializer
  logic               r_busy, r_err;
  logic [ID_W-1:0]    r_id;
  logic [7:0]         r_len, r_beat;
  logic [BURST_W-1:0] r_data;
  logic               r_last_hs;

  assign s_rvalid  = r_busy;
  assign s_rid     = r_id;
  assign s_rlast   = (r_beat == r_len);
  assign s_rresp   = r_err ? RESP_SLVERR : RESP_OKAY;
  assign s_rdata   = r_err ? '0 : r_data[32'(r_beat[$clog2(AXI_BEATS)-1:0]) * AXI_DW +: AXI_DW];
  assign r_last_hs = s_rvalid && s_rready && s_rlast;
  assign rsp_ready = !r_busy || r_last_hs;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      r_busy <= 1'b0; r_err <= 1'b0; r_id <= '0; r_len <= '0; r_beat <= '0;
    end else begin
      if (s_rvalid && s_rready) r_beat <= r_beat + 1'b1;
      if (r_last_hs) r_busy <= 1'b0;
      if (rsp_valid && rsp_ready) begin
        r_busy <= 1'b1;
        r_err  <= rsp_err;
        r_id   <= rsp_id;
        r_len  <= rsp_len;
        r_beat <= '0;
      end
    end
  end
  always_ff @(posedge clk)
    if (rsp_valid && rsp_ready) r_data <= rsp_data;

  // reads open from AR to the last R beat (max 2 x QDEPTH + RFD + 1, fits 8 bits)
  always_ff @(posedge clk or negedge rst_n)
    if (!rst_n) rd_open <= '0;
    else        rd_open <= rd_open + 8'(s_arvalid && s_arready) - 8'(r_last_hs);

  // ---------------- writes ----------------
  typedef struct packed {
    logic [ID_W-1:0]      id;
    logic [ADDR_BITS-1:0] addr;
    logic [7:0]           len;
    logic                 err;
  } aw_t;

  aw_t        aw_q [2];
  logic [1:0] aw_cnt;                       // max 2
  logic       aw_hs, aw_pop;
  logic [$clog2(B_DEPTH):0] pend_b;         // AW accepted, B not yet sent: max B_DEPTH

  assign s_awready = (aw_cnt < 2'd2) && (pend_b < ($clog2(B_DEPTH) + 1)'(B_DEPTH));
  assign aw_hs     = s_awvalid && s_awready;

  // W assembly on the oldest AW
  logic [7:0]             w_beat;
  logic [BURST_W-1:0]     asm_data;
  logic [BURST_BYTES-1:0] asm_mask;
  logic                   w_hs, w_last;
  // hold register
  logic                   h_v, h_err;
  logic [ID_W-1:0]        h_id;
  logic [ADDR_BITS-1:0]   h_addr;
  logic [BURST_W-1:0]     h_data;
  logic [BURST_BYTES-1:0] h_mask;
  logic                   h_done;

  assign w_last   = (aw_cnt != 0) && (w_beat == aw_q[0].len);
  assign s_wready = (aw_cnt != 0) && !(w_last && h_v);
  assign w_hs     = s_wvalid && s_wready;
  assign aw_pop   = w_hs && w_last;

  assign wr_req_valid = h_v && !h_err;
  assign wr_req_id    = h_id;
  assign wr_req_addr  = h_addr;
  assign wr_req_data  = h_data;
  assign wr_req_mask  = h_mask;
  assign h_done       = h_v && (h_err || wr_req_ready);
  assign ev_wr        = wr_req_valid && wr_req_ready;

  // the burst with the beat arriving now merged in
  function automatic logic [BURST_W-1:0] merged_data();
    logic [BURST_W-1:0] d;
    d = asm_data;
    if (w_beat < 8'(AXI_BEATS)) d[32'(w_beat[$clog2(AXI_BEATS)-1:0]) * AXI_DW +: AXI_DW] = s_wdata;
    return d;
  endfunction
  function automatic logic [BURST_BYTES-1:0] merged_mask();
    logic [BURST_BYTES-1:0] m;
    m = asm_mask;
    if (w_beat < 8'(AXI_BEATS)) m[32'(w_beat[$clog2(AXI_BEATS)-1:0]) * (AXI_DW / 8) +: AXI_DW / 8] = s_wstrb;
    return m;
  endfunction

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      aw_cnt <= '0; w_beat <= '0; h_v <= 1'b0; pend_b <= '0;
      for (int i = 0; i < 2; i++) aw_q[i] <= '0;
    end else begin
      // AW queue (push at the tail, pop from the head)
      case ({aw_hs, aw_pop})
        2'b10: begin aw_q[aw_cnt[0]] <= aw_now(); aw_cnt <= aw_cnt + 1'b1; end
        2'b01: begin aw_q[0] <= aw_q[1]; aw_cnt <= aw_cnt - 1'b1; end
        2'b11: begin
          if (aw_cnt == 2'd1) aw_q[0] <= aw_now();
          else begin aw_q[0] <= aw_q[1]; aw_q[1] <= aw_now(); end
        end
        default: ;
      endcase
      // W beats
      if (w_hs) w_beat <= w_last ? '0 : w_beat + 1'b1;
      // hold register
      if (h_done) h_v <= 1'b0;
      if (aw_pop) h_v <= 1'b1;
      pend_b <= pend_b + ($clog2(B_DEPTH) + 1)'(aw_hs) - ($clog2(B_DEPTH) + 1)'(s_bvalid && s_bready);
    end
  end

  always_ff @(posedge clk) begin           // payload: qualified by aw_cnt / h_v
    if (w_hs) begin
      asm_data <= w_last ? '0 : merged_data();
      asm_mask <= w_last ? '0 : merged_mask();
    end
    if (aw_pop) begin
      h_err  <= aw_q[0].err;
      h_id   <= aw_q[0].id;
      h_addr <= aw_q[0].addr;
      h_data <= merged_data();
      h_mask <= merged_mask();
    end
  end

  function automatic aw_t aw_now();
    return '{id: s_awid, addr: s_awaddr[ADDR_BITS-1:0], len: s_awlen,
             err: unsupported(s_awaddr, s_awlen, s_awsize, s_awburst)};
  endfunction

  // B FIFO
  logic [ID_W-1:0]          b_id   [B_DEPTH];
  logic                     b_err  [B_DEPTH];
  logic [$clog2(B_DEPTH)-1:0] b_w, b_r;
  logic [$clog2(B_DEPTH):0]   b_cnt;      // max B_DEPTH (pend_b bounds it)
  logic                       b_pop;

  assign s_bvalid = (b_cnt != 0);
  assign s_bid    = b_id[b_r];
  assign s_bresp  = b_err[b_r] ? RESP_SLVERR : RESP_OKAY;
  assign b_pop    = s_bvalid && s_bready;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      b_w <= '0; b_r <= '0; b_cnt <= '0;
    end else begin
      if (h_done) b_w <= b_w + 1'b1;
      if (b_pop)  b_r <= b_r + 1'b1;
      b_cnt <= b_cnt + ($clog2(B_DEPTH) + 1)'(h_done) - ($clog2(B_DEPTH) + 1)'(b_pop);
    end
  end
  always_ff @(posedge clk)
    if (h_done) begin
      b_id[b_w]  <= h_id;
      b_err[b_w] <= h_err;
    end

  assign fe_idle = (aw_cnt == 0) && !h_v && (pend_b == 0) && (rd_open == 0) && !r_busy;
endmodule
