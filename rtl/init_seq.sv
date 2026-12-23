// init_seq: simplified power-up sequence (spec 3.2 item 8). Not a JEDEC claim.
//   reset -> wait INIT_T_RESET_WAIT -> INIT_N_MRS x MRS, INIT_T_MRD apart -> wait INIT_T_ZQINIT -> done
// The MRS payload (mode-register index) travels on the row field. Until `done`, the scheduler issues
// nothing (rule S05); the sequence exists so that reset tests mean something.
module init_seq
  import mc_cfg_pkg::*;
  import mc_pkg::*;
(
  input  logic                clk,
  input  logic                rst_n,
  output cmd_e                cmd,
  output logic [ROW_BITS-1:0] mr_index,
  output logic                done
);
  typedef enum logic [1:0] {S_WAIT, S_MRS, S_ZQ, S_DONE} st_e;
  st_e         st;
  logic [15:0] timer;
  logic [7:0]  n;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      st    <= S_WAIT;
      timer <= 16'(INIT_T_RESET_WAIT);
      n     <= '0;
    end else begin
      if (timer != 0) timer <= timer - 1'b1;
      case (st)
        S_WAIT: if (timer == 0) st <= S_MRS;
        S_MRS:  if (timer == 0) begin                       // one MRS issues in this cycle
                  n     <= n + 1'b1;
                  timer <= 16'(INIT_T_MRD - 1);
                  if (n == 8'(INIT_N_MRS - 1)) begin
                    st    <= S_ZQ;
                    timer <= 16'(INIT_T_ZQINIT);
                  end
                end
        S_ZQ:   if (timer == 0) st <= S_DONE;
        default: ;
      endcase
    end
  end

  assign cmd      = (st == S_MRS && timer == 0) ? CMD_MRS : CMD_NOP;
  assign mr_index = ROW_BITS'(n);
  assign done     = (st == S_DONE);
endmodule
