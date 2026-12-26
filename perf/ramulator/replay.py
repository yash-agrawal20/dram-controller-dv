#!/usr/bin/env python3
"""replay.py: replay a Stage 9 trace in Ramulator 2.1 (runs inside the mc-ramulator2 container).

The trace's byte addresses are decoded with our own mapping (perf/mc_addr.py, RoBaCo or BG-XOR) and
re-encoded as the flat address that Ramulator's RoBaRaCoCh mapper decodes to the same bank group, bank,
row and column. So both simulators see the same DRAM coordinates, whichever of our mappings is studied.
(Ramulator's ReadWriteTrace frontend takes coordinates directly but leaves each request's flat address at
-1, and the controller keys write coalescing and read forwarding on that address, so every write after the
first would be "coalesced". The load/store frontend keeps addresses unique.)

Controller set as close to mc_lite as Ramulator allows: one channel, one rank (HBM2: pseudo-channel 0),
16-entry read and write buffers, write watermarks 0.25 / 0.75 (mc_lite 4 / 12 of 16), FR-FCFS, open
page, all-bank refresh, frontend and memory at the same clock (one request offered per DRAM clock).

Usage (in the container, repo mounted at /repo):
  python3 /repo/perf/ramulator/replay.py <DDR4|HBM2> <trace> <robaco|xor> <out.json> [read buffer size]
"""
import json
import sys
import tempfile

sys.path.insert(0, "/repo/perf")
import mc_addr          # noqa: E402
import ramulator        # noqa: E402

PRESETS = {
    "DDR4": dict(cls="DDR4", org="DDR4_8Gb_x8", timing="DDR4_2400R"),
    "HBM2": dict(cls="HBM2", org="HBM2_4Gb", timing="HBM2_2000Mbps"),
}


def flat(g, prof, bg, bank, row, col):
    # RoBaRaCoCh, LSB first: tx offset, column, then the levels below Row in order, then Row.
    # DDR4 levels: Rank (1 -> 0 bits), BankGroup, Bank, Row. HBM2: PseudoChannel (2 -> 1 bit, use 0),
    # Sid (1 -> 0 bits), BankGroup, Bank, Row.
    a = row
    a = (a << g["bank_bits"]) | bank
    a = (a << g["bg_bits"]) | bg
    if prof == "HBM2":
        a = a << 1                       # pseudo-channel 0
    a = (a << g["col_bits"]) | col
    return a << g["offset_bits"]


def main():
    global RB
    prof, trace, mapping, out = sys.argv[1:5]
    RB = int(sys.argv[5]) if len(sys.argv) > 5 else 16      # read buffer size (sensitivity runs only)
    g = mc_addr.geometry(prof, "/repo")
    xor = mapping == "xor"
    n_rd = n_wr = 0
    with open(trace) as f, tempfile.NamedTemporaryFile("w", suffix=".trace", delete=False) as t:
        for line in f:
            op, a, _ = line.split()
            bg, bank, row, col = mc_addr.decode(g, int(a, 16), xor)
            t.write(f"{'ST' if op == 'W' else 'LD'} 0x{flat(g, prof, bg, bank, row, col):x}\n")
            n_rd += op == "R"
            n_wr += op == "W"
        tpath = t.name

    p = PRESETS[prof]
    dram = getattr(ramulator.dram, p["cls"])(org_preset=p["org"], timing_preset=p["timing"],
                                             **({"rank": 1} if prof == "DDR4" else {}))
    ctrl_cls = ramulator.controller.GenericDDR if prof == "DDR4" else ramulator.controller.HBM12
    ctrl = ctrl_cls(dram=dram, scheduler=ramulator.scheduler.FRFCFS(),
                    refresh_manager=ramulator.refresh_manager.AllBank(),
                    row_policy=ramulator.row_policy.Open(),
                    addr_mapper=ramulator.addr_mapper.RoBaRaCoCh(),
                    read_buffer_size=RB, write_buffer_size=16,
                    wr_low_watermark=0.25, wr_high_watermark=0.75)
    mem = ramulator.memory_system.GenericDRAM(clock_ratio=1, controllers=[ctrl],
                                              channel_mapper=ramulator.channel_mapper.CacheLineInterleave())
    fe = ramulator.frontend.LoadStoreTrace(clock_ratio=1, path=tpath)
    sim = ramulator.Simulation(fe, mem)
    sim.run()
    st = sim.stats
    c = st["memory_system"]["controller"]
    res = {k: c[k] for k in ["cycles", "row_hits", "row_misses", "row_conflicts", "read_row_hits",
                             "read_row_misses", "read_row_conflicts", "write_row_hits", "write_row_misses",
                             "write_row_conflicts", "num_read_reqs", "num_write_reqs", "num_read_reqs_served",
                             "num_write_reqs_served", "num_read_reqs_forwarded", "num_write_reqs_coalesced",
                             "avg_read_latency", "read_queue_len_avg", "write_queue_len_avg",
                             "num_maintenance_reqs_served", "total_throughput_MBps"]}
    res.update(profile=prof, mapping=mapping, trace=trace, trace_reads=n_rd, trace_writes=n_wr,
               burst_bytes=g["burst_bytes"], burst_clk=g["burst_clk"], tck_ps=g["tck_ps"])
    with open(out, "w") as f:
        json.dump(res, f, indent=1)
    print(json.dumps({k: res[k] for k in ["cycles", "row_hits", "row_misses", "row_conflicts",
                                          "num_read_reqs_served", "num_write_reqs_served",
                                          "num_write_reqs_coalesced", "num_read_reqs_forwarded",
                                          "avg_read_latency"]}))


if __name__ == "__main__":
    main()
