// apb_regs: APB3 configuration slave (spec 3.1, docs/regmap.md).
//
// No wait states (PREADY = 1). An access completes in its ACCESS phase (PSEL && PENABLE). PSLVERR is
// raised, and a write is dropped, for [D22]:
//   - an unmapped or unaligned address (reads too; the read data is then 0);
//   - a write to a read-only register (ID, STATUS, the counters);
//   - a write to CTRL or a timing register while the controller is not idle (P7);
//   - a value the controller cannot use: page_policy = 3, or WBUF_WM with hi = 0, hi > QDEPTH or lo >= hi.
// Timing registers are reached through timing_get / timing_set, generated from the same TIMING list as the
// timing_t bundle (scripts/gen_cfg.py), so the register map cannot drift from the bundle.
//
// Performance counters are 32-bit and saturate. RD_LAT_SUM is 64-bit: the sum of all read latencies
// (AR handshake to the last R beat) equals the sum over cycles of the number of reads open, so it adds
// `rd_open` every cycle (Little's law) [D21] instead of time-stamping each read.
module apb_regs
  import mc_cfg_pkg::*;
  import mc_pkg::*;
(
  input  logic                clk,
  input  logic                rst_n,
  // APB3
  input  logic                psel,
  input  logic                penable,
  input  logic                pwrite,
  input  logic [11:0]         paddr,
  input  logic [31:0]         pwdata,
  output logic [31:0]         prdata,
  output logic                pready,
  output logic                pslverr,
  // configuration out
  output timing_t             tim,
  output ctrl_t               ctrl,
  output pol_t                pol,
  // status in
  input  logic                init_done,
  input  logic                idle,
  input  logic                drain_mode,
  input  logic [DEBT_W-1:0]   ref_debt,
  input  logic [QIDX_W:0]     rq_count,
  input  logic [QIDX_W:0]     wq_count,
  input  logic                err_ref_overflow,
  input  logic                err_wr_late,
  input  logic                err_rd_orphan,
  // events in
  input  ev_t                 ev,
  input  logic                ev_rd,
  input  logic                ev_wr,
  input  logic [7:0]          rd_open
);
  localparam logic [11:0] A_ID = 12'h000, A_STATUS = 12'h004, A_CTRL = 12'h008, A_STARVE = 12'h00C,
                          A_ADAPT = 12'h010, A_WM = 12'h014, A_CNTCTL = 12'h018;
  localparam logic [11:0] A_CNT0 = 12'h100;
  localparam integer      N_CNT = 11;      // RD, WR, HIT, MISS, CONFLICT, REF, POSTPONED, LAT_LO, LAT_HI, STARVE, FWD
  localparam logic [7:0]  VERSION = 8'd1;

  // ---------------- decode ----------------
  logic        acc, wr, rd_only, idle_only, mapped, is_timing, is_cnt, bad_value;
  int unsigned t_idx, c_idx;

  always_comb begin
    acc       = psel && penable;
    wr        = acc && pwrite;
    is_timing = (paddr >= 12'(TIMING_REG_BASE)) && (paddr < 12'(TIMING_REG_BASE + 4 * N_TIMING));
    is_cnt    = (paddr >= A_CNT0) && (paddr < A_CNT0 + 12'(4 * N_CNT));
    t_idx     = int'(paddr - 12'(TIMING_REG_BASE)) >> 2;
    c_idx     = int'(paddr - A_CNT0) >> 2;
    mapped    = (paddr[1:0] == 2'b00) &&
                (paddr inside {A_ID, A_STATUS, A_CTRL, A_STARVE, A_ADAPT, A_WM, A_CNTCTL} || is_timing || is_cnt);
    rd_only   = paddr inside {A_ID, A_STATUS} || is_cnt;
    idle_only = (paddr == A_CTRL) || is_timing;
    bad_value = 1'b0;
    if (paddr == A_CTRL && pwdata[2:1] == 2'd3) bad_value = 1'b1;
    if (paddr == A_WM) begin
      if (pwdata[12:8] == 5'd0 || 32'(pwdata[12:8]) > QDEPTH || pwdata[4:0] >= pwdata[12:8]) bad_value = 1'b1;
    end
  end

  assign pready  = 1'b1;
  assign pslverr = acc && (!mapped || (pwrite && (rd_only || (idle_only && !idle) || bad_value)));

  logic do_wr;
  assign do_wr = wr && !pslverr;

  // ---------------- registers ----------------
  logic        cnt_clr;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      tim  <= TIMING_DEF;
      ctrl <= CTRL_DEF;
      pol  <= POL_DEF;
    end else if (do_wr) begin
      if (is_timing) tim <= timing_set(tim, t_idx, pwdata);
      case (paddr)
        A_CTRL: ctrl <= '{refpb_en: pwdata[6] && (REFPB_EN != 0), ref_postpone_en: pwdata[5],
                          starve_en: pwdata[4], addr_map: pwdata[3], page_policy: pwdata[2:1],
                          sched_mode: pwdata[0]};
        A_STARVE: pol.starve_cap <= pwdata[WAIT_W-1:0];
        A_ADAPT:  pol.adapt_k    <= pwdata[WAIT_W-1:0];
        A_WM: begin
          pol.wm_lo <= (QIDX_W + 1)'(pwdata[4:0]);
          pol.wm_hi <= (QIDX_W + 1)'(pwdata[12:8]);
        end
        default: ;
      endcase
    end
  end
  assign cnt_clr = do_wr && (paddr == A_CNTCTL) && pwdata[0];

  // ---------------- performance counters ----------------
  logic [31:0] cnt [N_CNT];
  logic [63:0] lat;
  logic [N_CNT-1:0] inc;
  always_comb begin
    inc    = '0;
    inc[0] = ev_rd;
    inc[1] = ev_wr;
    inc[2] = ev.hit;
    inc[3] = ev.miss;
    inc[4] = ev.conflict;
    inc[5] = ev.refresh;
    inc[6] = ev.postponed;
    inc[9] = ev.starve;
    inc[10] = ev.fwd;
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      for (int i = 0; i < N_CNT; i++) cnt[i] <= '0;
      lat <= '0;
    end else if (cnt_clr) begin
      for (int i = 0; i < N_CNT; i++) cnt[i] <= '0;
      lat <= '0;
    end else begin
      for (int i = 0; i < N_CNT; i++)
        if (inc[i] && cnt[i] != 32'hFFFF_FFFF) cnt[i] <= cnt[i] + 1'b1;
      lat <= lat + 64'(rd_open);
    end
  end

  // ---------------- read data ----------------
  always_comb begin
    prdata = '0;
    if (acc && !pwrite && mapped) begin
      if (is_timing) prdata = timing_get(tim, t_idx);
      else if (is_cnt) begin
        case (c_idx)
          7:       prdata = lat[31:0];
          8:       prdata = lat[63:32];
          default: prdata = cnt[c_idx];
        endcase
      end else
        case (paddr)
          A_ID:     prdata = {VERSION, 8'(BL), 8'(N_BANKS), 8'(PROFILE_ID)};
          A_STATUS: prdata = 32'({err_rd_orphan, err_wr_late, err_ref_overflow, 5'(wq_count), 5'(rq_count),
                                  4'(ref_debt), drain_mode, idle, init_done});
          A_CTRL:   prdata = 32'({ctrl.refpb_en, ctrl.ref_postpone_en, ctrl.starve_en, ctrl.addr_map,
                                  ctrl.page_policy, ctrl.sched_mode});
          A_STARVE: prdata = 32'(pol.starve_cap);
          A_ADAPT:  prdata = 32'(pol.adapt_k);
          A_WM:     prdata = 32'({3'b0, 5'(pol.wm_hi), 3'b0, 5'(pol.wm_lo)});
          default:  prdata = '0;           // CNT_CTRL is write-only and reads 0
        endcase
    end
  end
endmodule
