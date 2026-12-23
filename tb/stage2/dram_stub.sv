// dram_stub: minimal DRAM behaviour for the Stage 2 directed bench. NOT the verification model
// (tb/model/dram_model.sv, Stage 3, checks every timing rule). This stub only:
//   - tracks open rows (ACT/PRE/PREA/RDA/WRA) so a CAS knows its row,
//   - stores write data that arrives with wvalid, in WR order,
//   - returns read data CL cycles after each RD, BURST_CLK beats with rvalid,
//   - counts protocol errors: CAS to a closed bank, ACT to an open bank, overlapping read returns.
module dram_stub
  import mc_cfg_pkg::*;
  import mc_pkg::*;
(
  input  logic                clk,
  input  logic                rst_n,
  input  timing_t             tim,
  input  cmd_e                cmd,
  input  logic [BG_W-1:0]     bg,
  input  logic [BANK_BITS-1:0] bank,
  input  logic [ROW_BITS-1:0] row,
  input  logic [COL_BITS-1:0] col,
  input  logic                wvalid,
  input  logic [DATA_W-1:0]   wdata,
  input  logic [DATA_W/8-1:0] wmask,
  output logic                rvalid,
  output logic [DATA_W-1:0]   rdata
);
  typedef logic [ROW_BITS+RIDX_W+COL_BITS-1:0] key_t;
  logic [BURST_W-1:0]  mem [key_t];
  logic                open_q [N_BANKS];
  logic [ROW_BITS-1:0] row_q  [N_BANKS];
  key_t                wr_keys[$];
  key_t                rd_keys[$];
  longint              rd_due [$];
  longint              cyc;
  int                  errors, n_cmd [16];
  int                  wbeat, rbeat;
  logic [BURST_W-1:0]  wbuf;

  function automatic int bidx_of(input logic [BG_W-1:0] g, input logic [BANK_BITS-1:0] b);
    return (HAS_BG != 0) ? int'(g) * N_BANK_PER_BG + int'(b) : int'(b);
  endfunction

  initial begin
    for (int i = 0; i < N_BANKS; i++) open_q[i] = 1'b0;
    cyc = 0; errors = 0; wbeat = 0; rbeat = 0;
    foreach (n_cmd[i]) n_cmd[i] = 0;
    rvalid = 1'b0; rdata = '0;
  end

  always @(posedge clk) begin
    int b;
    cyc++;
    if (rst_n) begin
      b = bidx_of(bg, bank);
      n_cmd[int'(cmd)]++;
      case (cmd)
        CMD_ACT: begin
          if (open_q[b]) begin errors++; $display("STUB ERROR @%0d: ACT to open bank %0d", cyc, b); end
          open_q[b] = 1'b1; row_q[b] = row;
        end
        CMD_PRE:  open_q[b] = 1'b0;
        CMD_PREA: for (int i = 0; i < N_BANKS; i++) open_q[i] = 1'b0;
        CMD_RD, CMD_RDA, CMD_WR, CMD_WRA: begin
          if (!open_q[b]) begin errors++; $display("STUB ERROR @%0d: %s to closed bank %0d", cyc, cmd.name(), b); end
          if (is_wr(cmd)) wr_keys.push_back({row_q[b], RIDX_W'(b), col});
          else begin
            rd_keys.push_back({row_q[b], RIDX_W'(b), col});
            rd_due.push_back(cyc + longint'(tim.cl));
          end
          if (cmd inside {CMD_RDA, CMD_WRA}) open_q[b] = 1'b0;
        end
        default: ;
      endcase
      // write data beats
      if (wvalid) begin
        for (int k = 0; k < DATA_W / 8; k++)
          if (wmask[k]) wbuf[wbeat * DATA_W + k * 8 +: 8] = wdata[k * 8 +: 8];
          else          wbuf[wbeat * DATA_W + k * 8 +: 8] = (mem.exists(wr_keys[0]))
                                                           ? mem[wr_keys[0]][wbeat * DATA_W + k * 8 +: 8] : 8'hFF;  // unwritten = all ones, as on read
        wbeat++;
        if (wbeat == BURST_CLK) begin
          if (wr_keys.size() == 0) begin errors++; $display("STUB ERROR @%0d: write data without WR", cyc); end
          else mem[wr_keys.pop_front()] = wbuf;
          wbeat = 0;
        end
      end
    end
    // Read data: driven with <= on the edge that ends cycle RD + CL - 1, so the DUT samples beat 0
    // on the edge of cycle RD + CL (same block as cyc++, so there is no race on cyc).
    if (rd_due.size() != 0 && cyc >= rd_due[0] - 1) begin
      logic [BURST_W-1:0] d;
      if (cyc > rd_due[0] - 1 && rbeat == 0) begin errors++; $display("STUB ERROR @%0d: read return late", cyc); end
      d = mem.exists(rd_keys[0]) ? mem[rd_keys[0]] : {BURST_W{1'b1}};
      rvalid <= 1'b1;
      rdata  <= d[rbeat * DATA_W +: DATA_W];
      rbeat++;
      if (rbeat == BURST_CLK) begin
        rbeat = 0;
        void'(rd_keys.pop_front());
        void'(rd_due.pop_front());
      end
    end else begin
      rvalid <= 1'b0;
      rdata  <= '0;
    end
  end

endmodule
