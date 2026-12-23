// bank_fsm: state of one bank (spec 3.2 item 3).
//
// [D6] All timing lives in timing_tracker. This block stores only what the tracker cannot know:
// whether the bank is open and which row. The transient states (ACTIVATING, PRECHARGING,
// REFRESHING) are derived from the tracker's counters, so the FSM and the tracker can never
// disagree about when a bank becomes usable (two timers for one rule is a classic bug source).
//
// Auto-precharge (RDA/WRA) closes the bank at issue [D7]: no further CAS may target it, and the
// tracker holds the next ACT for the internal precharge (T08/T09).
//
// `idle_cnt` counts cycles since the last ACT or CAS to this bank (saturating, max 0xFFFF). The adaptive
// page policy closes an open bank once it reaches ADAPT_IDLE [D17].
module bank_fsm
  import mc_cfg_pkg::*;
  import mc_pkg::*;
#(
  parameter int unsigned BANK = 0
) (
  input  logic                clk,
  input  logic                rst_n,
  input  cmd_e                cmd,
  input  logic [RIDX_W-1:0]   cmd_bidx,
  input  logic [ROW_BITS-1:0] cmd_row,
  input  logic                act_wait,    // from timing_tracker
  input  logic                cas_wait,
  input  logic                rank_busy,
  output logic                is_open,
  output logic [ROW_BITS-1:0] open_row,
  output logic [15:0]         idle_cnt,
  output bank_state_e         state
);
  logic hit, last_refpb;
  assign hit = (cmd_bidx == RIDX_W'(BANK));

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      is_open    <= 1'b0;
      open_row   <= '0;
      last_refpb <= 1'b0;
      idle_cnt   <= '0;
    end else begin
      if (hit && (cmd == CMD_ACT || is_cas(cmd))) idle_cnt <= '0;
      else if (idle_cnt != 16'hFFFF)              idle_cnt <= idle_cnt + 1'b1;
      if (hit && cmd == CMD_ACT) begin
        is_open    <= 1'b1;
        open_row   <= cmd_row;
        last_refpb <= 1'b0;
      end
      if ((hit && cmd inside {CMD_PRE, CMD_RDA, CMD_WRA}) || cmd == CMD_PREA)
        is_open <= 1'b0;                                       // [D7]
      if (hit && cmd == CMD_REFPB) last_refpb <= 1'b1;         // cleared by the next ACT
    end
  end

  always_comb begin
    if (is_open)                      state = cas_wait ? BS_ACTIVATING : BS_ACTIVE;
    else if (rank_busy)               state = BS_REFRESHING;
    else if (act_wait && last_refpb)  state = BS_REFRESHING;
    else if (act_wait)                state = BS_PRECHARGING;
    else                              state = BS_IDLE;
  end
endmodule
