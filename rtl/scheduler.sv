// scheduler: picks the one command issued this cycle (spec 3.2 items 4-6; P9).
//
// For every queued entry (reads 0..QDEPTH-1, writes QDEPTH..2*QDEPTH-1) it computes the next command the
// entry needs and whether that command is legal now:
//   unsupported read (SLVERR) or forwardable read -> released without DRAM ("virtual")    [D16, D19]
//   bank closed           -> ACT                    (timing: ok_act)
//   bank open, same row   -> RD/WR, or RDA/WRA when the page policy is closed
//                                                   (timing: ok_rd/ok_wr; data-path credits [D9])
//   bank open, other row  -> PRE                    (timing: ok_pre)
//
// Hazards [D15]. An entry is eligible only if it does not overtake an older entry it depends on:
//   - a read waits for every older read of its ID (P5: same-ID responses in order);
//   - a read with an older write to its address in the write buffer (RAW) is served from the youngest
//     such write if that write covers the whole burst (forwarding), else it waits until the write issues;
//   - a write waits for every older read (WAR) and every older write (WAW) to its address.
// Every rule waits only on older entries, so the oldest entry is always eligible: no deadlock.
//
// Selection:
//   - Head-of-line mode: FCFS [D11], or FR-FCFS once the oldest entry has waited STARVE_CAP cycles with
//     the cap on [D14]. Only the oldest entry may issue; if its command is not legal, no request issues.
//   - Otherwise FR-FCFS [D13]: among eligible entries whose command is legal, prefer (1) the preferred
//     class: reads, or writes in drain mode; the other class may issue only when the preferred class has
//     no eligible entry or the entry unblocks one of it; (2) CAS and virtual releases over ACT/PRE (row
//     hits first); (3) the oldest. A PRE is held back while any queued request hits the bank's open row.
//
// Refresh has priority over requests [D12, D18]:
//   all-bank: refresh runs when `urgent`, or when `due` and no request is queued: one PREA if any bank is
//             open, then REF. While urgent, no DRAM request command issues.
//   per-bank: refresh runs when `urgent`, or when `due` and no queued request targets the next bank:
//             PRE that bank if open, then REFpb. Requests to other banks keep going; while urgent, a
//             request to the target bank waits.
// Adaptive page policy [D17]: in a cycle with nothing else to issue, close an open bank that has been
// idle for ADAPT_IDLE cycles and that no queued request needs.
// PRE is issued only to an open bank and PREA only when some bank is open (rule C03).
module scheduler
  import mc_cfg_pkg::*;
  import mc_pkg::*;
(
  input  logic                    clk,
  input  logic                    rst_n,
/* verilator lint_off UNUSEDSIGNAL */  // refresh and address-map bits, and the watermarks, are used elsewhere
  input  ctrl_t                   ctrl,
  input  pol_t                    pol,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic                    drain,
  input  logic                    init_done,
  input  cmd_e                    init_cmd,
  input  logic [ROW_BITS-1:0]     init_mr,
  // queues
  input  logic [QDEPTH-1:0]       rq_valid,
  input  req_t                    rq_entry [QDEPTH],
  input  logic [WAIT_W-1:0]       rq_wait  [QDEPTH],
  input  logic [QDEPTH-1:0]       wq_valid,
  input  req_t                    wq_entry [QDEPTH],
  input  logic [WAIT_W-1:0]       wq_wait  [QDEPTH],
  input  logic [QDEPTH-1:0]       wq_full,
  input  logic [2*QDEPTH-1:0]     older [2*QDEPTH],   // older[i][k]: slot i arrived before slot k [D4]
  // bank state
  input  logic [N_BANKS-1:0]      bank_open,
  input  logic [ROW_BITS-1:0]     bank_row  [N_BANKS],
  input  logic [WAIT_W-1:0]       bank_idle [N_BANKS],
  // timing
  input  logic [N_BANKS-1:0]      ok_act,
  input  logic [N_BANKS-1:0]      ok_rd,
  input  logic [N_BANKS-1:0]      ok_wr,
  input  logic [N_BANKS-1:0]      ok_pre,
  input  logic [N_BANKS-1:0]      ok_refpb,
  input  logic                    ok_prea,
  input  logic                    ok_ref,
  // refresh
  input  logic                    ref_due,
  input  logic                    ref_urgent,
  input  logic                    pb_mode,
  input  logic [RIDX_W-1:0]       pb_bank,
  // data-path credits
  input  logic                    rd_credit,
  input  logic                    wr_credit,
  // command out
  output cmd_e                    cmd,
  output logic [RIDX_W-1:0]       cmd_bidx,
  output logic [ROW_BITS-1:0]     cmd_row,
  output logic [COL_BITS-1:0]     cmd_col,
  output logic [ID_W-1:0]         cmd_id,
  // dequeue on CAS or virtual release
  output logic                    rq_deq,
  output logic                    wq_deq,
  output logic [QIDX_W-1:0]       deq_idx,
  output logic                    virt,           // a read released without DRAM this cycle
  output logic                    virt_err,       // ... unsupported (SLVERR)
  output logic [7:0]              virt_len,
  output logic [QIDX_W-1:0]       fwd_src,        // ... forwarded from this write-buffer slot
  // classification marks [D20]
  output logic [QDEPTH-1:0]       rq_mark_miss,
  output logic [QDEPTH-1:0]       rq_mark_conflict,
  output logic [QDEPTH-1:0]       wq_mark_miss,
  output logic [QDEPTH-1:0]       wq_mark_conflict,
  // status
  output logic                    starve_served,  // the request served this cycle was picked by the cap
  output logic                    hol_mode,       // head-of-line this cycle (FCFS or cap)
  output logic                    ref_active,     // refresh owns the bus this cycle
  output logic                    ref_commit      // a refresh has closed banks and must finish [BUG-002]
);
  localparam integer NE = 2 * QDEPTH;
  localparam integer EW = $clog2(NE);

  /* verilator lint_off UNUSEDSIGNAL */  // the address fields only
  function automatic logic same_addr(input req_t a, input req_t b);
    return (a.row == b.row) && (a.bidx == b.bidx) && (a.col == b.col);
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // ---------------- hazards [D15] ----------------
  logic [QDEPTH-1:0] id_blk, raw_found, r_needed, war_blk, waw_blk, w_needed;
  logic [QIDX_W-1:0] raw_src [QDEPTH];
  always_comb
    for (int r = 0; r < QDEPTH; r++) begin
      id_blk[r]    = 1'b0;
      raw_found[r] = 1'b0;
      raw_src[r]   = '0;
      r_needed[r]  = 1'b0;
      for (int o = 0; o < QDEPTH; o++)
        if (o != r && rq_valid[o] && rq_entry[o].id == rq_entry[r].id && older[o][r])
          id_blk[r] = 1'b1;
      if (!rq_entry[r].err)
        for (int w = 0; w < QDEPTH; w++)
          if (wq_valid[w] && same_addr(wq_entry[w], rq_entry[r])) begin
            if (older[QDEPTH + w][r]) begin
              if (!raw_found[r] || older[QDEPTH + 32'(raw_src[r])][QDEPTH + w]) raw_src[r] = QIDX_W'(w);
              raw_found[r] = 1'b1;
            end else
              r_needed[r] = 1'b1;               // an older read to a younger write's address: the write waits on it
          end
    end

  always_comb
    for (int w = 0; w < QDEPTH; w++) begin
      war_blk[w]  = 1'b0;
      waw_blk[w]  = 1'b0;
      w_needed[w] = 1'b0;
      for (int r = 0; r < QDEPTH; r++)
        if (rq_valid[r] && !rq_entry[r].err && same_addr(rq_entry[r], wq_entry[w])) begin
          if (older[r][QDEPTH + w]) war_blk[w]  = 1'b1;
          else                                             w_needed[w] = 1'b1;
        end
      for (int o = 0; o < QDEPTH; o++)
        if (o != w && wq_valid[o] && same_addr(wq_entry[o], wq_entry[w]) && older[QDEPTH + o][QDEPTH + w])
          waw_blk[w] = 1'b1;
    end

  // ---------------- unified view ----------------
  logic [NE-1:0] e_valid, e_elig, e_needed, e_virt, e_fwd;
  req_t          e      [NE];
  logic [WAIT_W-1:0] e_wait [NE];
  always_comb
    for (int i = 0; i < QDEPTH; i++) begin
      e_valid[i]           = rq_valid[i];
      e[i]                 = rq_entry[i];
      e_wait[i]            = rq_wait[i];
      e_fwd[i]             = raw_found[i] && wq_full[raw_src[i]];
      e_virt[i]            = rq_entry[i].err || e_fwd[i];
      e_elig[i]            = rq_valid[i] && !id_blk[i] && !(raw_found[i] && !e_fwd[i]);
      e_needed[i]          = r_needed[i];
      e_valid[QDEPTH + i]  = wq_valid[i];
      e[QDEPTH + i]        = wq_entry[i];
      e_wait[QDEPTH + i]   = wq_wait[i];
      e_fwd[QDEPTH + i]    = 1'b0;
      e_virt[QDEPTH + i]   = 1'b0;
      e_elig[QDEPTH + i]   = wq_valid[i] && !war_blk[i] && !waw_blk[i];
      e_needed[QDEPTH + i] = w_needed[i];
    end

  // ---------------- per-entry next command and readiness ----------------
  cmd_e          e_cmd   [NE];
  logic [NE-1:0] e_ready, e_hit;
  logic [N_BANKS-1:0] bank_wanted;
  always_comb begin
    bank_wanted = '0;
    for (int i = 0; i < NE; i++) begin
      logic [RIDX_W-1:0] b;
      logic              hit, closed_pg;
      b         = e[i].bidx;
      closed_pg = (ctrl.page_policy == 2'd1);
      hit       = bank_open[b] && (bank_row[b] == e[i].row);
      e_hit[i]  = hit;
      if (e_virt[i]) begin
        e_cmd[i]   = CMD_NOP;
        e_ready[i] = rd_credit;
      end else if (!bank_open[b]) begin
        e_cmd[i]   = CMD_ACT;
        e_ready[i] = ok_act[b];
      end else if (hit) begin
        if (e[i].is_write) begin
          e_cmd[i]   = closed_pg ? CMD_WRA : CMD_WR;
          e_ready[i] = ok_wr[b] && wr_credit;
        end else begin
          e_cmd[i]   = closed_pg ? CMD_RDA : CMD_RD;
          e_ready[i] = ok_rd[b] && rd_credit;
        end
      end else begin
        e_cmd[i]   = CMD_PRE;
        e_ready[i] = ok_pre[b];
      end
      e_ready[i] = e_ready[i] && e_valid[i];
      if (e_valid[i] && !e_virt[i]) bank_wanted[b] = 1'b1;
    end
  end

  always_comb
    for (int i = 0; i < QDEPTH; i++) begin
      rq_mark_miss[i]     = (e_cmd[i] == CMD_ACT);
      rq_mark_conflict[i] = (e_cmd[i] == CMD_PRE);
      wq_mark_miss[i]     = (e_cmd[QDEPTH + i] == CMD_ACT);
      wq_mark_conflict[i] = (e_cmd[QDEPTH + i] == CMD_PRE);
    end

  // ---------------- the oldest entry ----------------
  logic          have_req;
  logic [EW-1:0] oldest;
  always_comb begin
    have_req = 1'b0;
    oldest   = '0;
    for (int i = 0; i < NE; i++)
      if (e_valid[i] && (!have_req || older[i][oldest])) begin
        have_req = 1'b1;
        oldest   = EW'(i);
      end
  end

  logic starving;
  assign starving = ctrl.sched_mode && ctrl.starve_en && have_req && (e_wait[oldest] >= pol.starve_cap);
  assign hol_mode = !ctrl.sched_mode || starving;

  // ---------------- refresh [D12, D18] ----------------
  logic any_open, ref_go, ref_ok;
  cmd_e ref_cmd;
  logic [RIDX_W-1:0] ref_bidx;
  always_comb begin
    any_open = |bank_open;
    ref_go   = init_done && (ref_urgent || ref_commit
                             || (ref_due && (pb_mode ? !bank_wanted[pb_bank] : !have_req)));
    ref_cmd  = CMD_NOP;
    ref_bidx = '0;
    ref_ok   = 1'b0;
    if (ref_go) begin
      if (!pb_mode) begin
        if (any_open) begin ref_cmd = CMD_PREA; ref_ok = ok_prea; end
        else          begin ref_cmd = CMD_REF;  ref_ok = ok_ref;  end
      end else begin
        ref_bidx = pb_bank;
        if (bank_open[pb_bank]) begin ref_cmd = CMD_PRE;   ref_ok = ok_pre[pb_bank];   end
        else                    begin ref_cmd = CMD_REFPB; ref_ok = ok_refpb[pb_bank]; end
      end
    end
  end

  // requests refresh holds back: all DRAM requests (all-bank) or those to the target bank (per-bank)
  logic [NE-1:0] ref_blk;
  always_comb
    for (int i = 0; i < NE; i++)
      ref_blk[i] = ref_go && (ref_urgent || ref_commit) && !e_virt[i] && (!pb_mode || e[i].bidx == pb_bank);

  // Once refresh has issued its PREA (all-bank) or PRE (per-bank), it is committed: it goes on to its REF
  // or REFpb even if a request arrives meanwhile, and holds the requests that would reopen those banks.
  // Without this an opportunistic refresh could close every bank and then be dropped [BUG-002].
  always_ff @(posedge clk or negedge rst_n)
    if (!rst_n)                                          ref_commit <= 1'b0;
    else if (ref_active && (cmd == CMD_PREA || cmd == CMD_PRE))   ref_commit <= 1'b1;
    else if (ref_active && (cmd == CMD_REF  || cmd == CMD_REFPB)) ref_commit <= 1'b0;

  // ---------------- FR-FCFS candidates [D13] ----------------
  // An entry may issue (timing aside) if it is eligible, its class is allowed and refresh does not hold it.
  // Only such entries keep a row open against a PRE: a hit that cannot issue itself must not block the PRE
  // another request needs (that would deadlock, e.g. a read hit held back by drain mode).
  logic                any_elig_r, any_elig_w;
  logic [NE-1:0]       allowed, cand, prio;
  logic [N_BANKS-1:0]  hit_pending;
  always_comb begin
    any_elig_r  = |e_elig[QDEPTH-1:0];
    any_elig_w  = |e_elig[NE-1:QDEPTH];
    hit_pending = '0;
    for (int i = 0; i < NE; i++) begin
      logic class_ok;
      if (i < QDEPTH) class_ok = !drain || !any_elig_w || e_needed[i];
      else            class_ok =  drain || !any_elig_r || e_needed[i];
      allowed[i] = e_elig[i] && class_ok && !ref_blk[i];
      if (allowed[i] && !e_virt[i] && e_hit[i]) hit_pending[e[i].bidx] = 1'b1;
    end
    for (int i = 0; i < NE; i++) begin
      cand[i] = allowed[i] && e_ready[i] && !(e_cmd[i] == CMD_PRE && hit_pending[e[i].bidx]);
      prio[i] = e_virt[i] || is_cas(e_cmd[i]);
    end
  end

  logic          pick_v;
  logic [EW-1:0] pick;
  always_comb begin
    pick_v = 1'b0;
    pick   = '0;
`ifdef CAP_OLDEST_FIRST
    // Stage 9 measurement variant, not the design (D14): once the cap fires, the oldest goes first when it
    // can issue; otherwise other requests may issue, by the FR-FCFS order, if they do not touch its bank.
    if (starving) begin
      if (e_ready[oldest] && !ref_blk[oldest]) begin
        pick_v = 1'b1;
        pick   = oldest;
      end else
        for (int i = 0; i < NE; i++)
          if (cand[i] && (e_virt[i] || e[i].bidx != e[oldest].bidx)
              && (!pick_v || (prio[i] && !prio[pick]) || (prio[i] == prio[pick] && older[i][pick]))) begin
            pick_v = 1'b1;
            pick   = EW'(i);
          end
    end else
`endif
    if (hol_mode) begin
      pick_v = have_req && e_ready[oldest] && !ref_blk[oldest];
      pick   = oldest;
    end else
      for (int i = 0; i < NE; i++)
        if (cand[i] && (!pick_v || (prio[i] && !prio[pick])
                        || (prio[i] == prio[pick] && older[i][pick]))) begin
          pick_v = 1'b1;
          pick   = EW'(i);
        end
  end

  // ---------------- adaptive close [D17] ----------------
  logic              close_v;
  logic [RIDX_W-1:0] close_b;
  always_comb begin
    close_v = 1'b0;
    close_b = '0;
    if (ctrl.page_policy == 2'd2)
      for (int b = N_BANKS - 1; b >= 0; b--)
        if (bank_open[b] && !bank_wanted[b] && bank_idle[b] >= pol.adapt_k && ok_pre[b]) begin
          close_v = 1'b1;
          close_b = RIDX_W'(b);
        end
  end

  // ---------------- final choice ----------------
  always_comb begin
    cmd           = CMD_NOP;
    cmd_bidx      = '0;
    cmd_row       = '0;
    cmd_col       = '0;
    cmd_id        = '0;
    rq_deq        = 1'b0;
    wq_deq        = 1'b0;
    deq_idx       = '0;
    virt          = 1'b0;
    virt_err      = 1'b0;
    virt_len      = '0;
    fwd_src       = '0;
    starve_served = 1'b0;
    ref_active    = 1'b0;
    if (!init_done) begin
      cmd     = init_cmd;
      cmd_row = init_mr;
    end else if (ref_go && ref_ok) begin
      cmd        = ref_cmd;
      cmd_bidx   = ref_bidx;
      ref_active = 1'b1;
    end else if (pick_v) begin
      cmd      = e_cmd[pick];
      cmd_bidx = e[pick].bidx;
      cmd_row  = e[pick].row;
      cmd_col  = e[pick].col;
      cmd_id   = e[pick].id;
      if (e_virt[pick] || is_cas(e_cmd[pick])) begin
        rq_deq        = !e[pick].is_write;
        wq_deq        =  e[pick].is_write;
        deq_idx       = QIDX_W'(pick);
        virt          = e_virt[pick];
        virt_err      = e[pick].err;
        virt_len      = e[pick].len;
        fwd_src       = raw_src[QIDX_W'(pick)];
`ifdef CAP_OLDEST_FIRST
        starve_served = starving && (pick == oldest);
`else
        starve_served = starving;
`endif
      end
    end else if (close_v) begin
      cmd      = CMD_PRE;
      cmd_bidx = close_b;
    end
  end
endmodule
