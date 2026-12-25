// mc_bind: binds the Stage 5 checkers into every mc_core (the Stage 2 bench, mc_lite, later the UVM bench).
// The command-bus checker sees the registered DRAM outputs, exactly what the DRAM sees; the controller
// checker sees the scheduler's choice and the queues.
bind mc_core dram_timing_checker u_tchk (
  .clk, .rst_n, .tim, .cmd(dram_cmd), .bg(dram_bg), .bank(dram_bank), .wvalid(dram_wvalid),
  .rvalid(dram_rvalid));

bind mc_core mc_ctrl_checker u_cchk (
  .clk, .rst_n, .ctrl, .pol, .rq_valid, .rq_entry, .rq_wait, .wq_valid, .wq_entry, .wq_wait,
  .s_cmd, .s_bidx, .rq_deq, .wq_deq, .deq_idx, .ref_active, .bank_wanted(u_sched.bank_wanted),
  .init_done, .tim, .hol_mode, .cand(u_sched.cand), .e_cmd(u_sched.e_cmd), .e_virt(u_sched.e_virt),
  .older);
