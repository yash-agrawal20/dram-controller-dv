// refresh: refresh timing and debt (spec 3.2 item 6).
//
// One refresh is owed every tREFI (all-bank mode) or every tREFIpb (LPDDR4 per-bank mode, one bank
// per REFpb, banks in round-robin order so every bank is covered once per 8 REFpb) [D8].
// The debt counts refreshes owed:
//   - due    : debt > 0. The scheduler refreshes opportunistically when no request is waiting.
//   - urgent : debt == REF_POSTPONE_MAX (8), or postponing is disabled and debt > 0. The scheduler
//              then stops opening rows and refreshes first.
// C01: the debt never exceeds 8. It needs the scheduler to finish a forced refresh within one tREFI;
// the worst case (close every bank, then tRPab) is a few hundred cycles, far below tREFI. Should it
// ever happen, the debt saturates and `overflow` (sticky, STATUS) records it; the checker asserts it
// never sets.
module refresh
  import mc_cfg_pkg::*;
  import mc_pkg::*;
(
  input  logic                clk,
  input  logic                rst_n,
  input  logic                en,          // init done
/* verilator lint_off UNUSEDSIGNAL */  // only tREFI / tREFIpb are used here
  input  timing_t             tim,
  /* verilator lint_on UNUSEDSIGNAL */
/* verilator lint_off UNUSEDSIGNAL */  // only the refresh bits are used here
  input  ctrl_t               ctrl,
  /* verilator lint_on UNUSEDSIGNAL */
  input  cmd_e                cmd,         // command issued this cycle
  input  logic [RIDX_W-1:0]   cmd_bidx,
  output logic                pb_mode,     // per-bank refresh in effect
  output logic [RIDX_W-1:0]   pb_bank,     // next bank to refresh in per-bank mode
  output logic [DEBT_W-1:0]   debt,
  output logic                due,
  output logic                urgent,
  output logic                postponed,   // pulse: an interval elapsed while a refresh was owed
  output logic                overflow     // sticky: debt would have exceeded the limit (never, C01)
);
  logic [TW_WIDE-1:0] timer, interval;
  logic               tick, done;

  assign pb_mode  = (REFPB_EN != 0) && ctrl.refpb_en;
  assign interval = pb_mode ? tim.trefipb : tim.trefi;
  assign tick     = en && (timer == 0);
  assign done     = pb_mode ? (cmd == CMD_REFPB && cmd_bidx == pb_bank) : (cmd == CMD_REF);

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      timer    <= '0;
      debt     <= '0;
      pb_bank  <= '0;
      overflow <= 1'b0;
    end else begin
      if (!en)       timer <= (interval == 0) ? '0 : interval - 1'b1;
      else if (tick) timer <= (interval == 0) ? '0 : interval - 1'b1;
      else           timer <= timer - 1'b1;

      case ({tick, done})
        2'b10: if (debt == DEBT_W'(REF_POSTPONE_MAX)) overflow <= 1'b1;
               else                                    debt <= debt + 1'b1;
        2'b01: if (debt != 0) debt <= debt - 1'b1;
        default: ;                                     // both or neither: unchanged
      endcase

      if (pb_mode && cmd == CMD_REFPB && cmd_bidx == pb_bank)
        pb_bank <= (pb_bank == RIDX_W'(N_BANKS - 1)) ? '0 : pb_bank + 1'b1;
    end
  end

  assign due       = (debt != 0);
  assign urgent    = (debt == DEBT_W'(REF_POSTPONE_MAX)) || (!ctrl.ref_postpone_en && debt != 0);
  assign postponed = tick && (debt != 0);
endmodule
