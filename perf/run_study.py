#!/usr/bin/env python3
"""run_study.py: Stage 9 performance study driver.

Runs every configuration in RUNS on every trace pattern with the trace-replay bench (scripts/run_perf.sh),
and the Ramulator 2.1 replays (perf/ramulator/replay.py in Docker under WSL), then writes
perf/results/summary.csv (one row per run) for perf/analyse.py. Raw outputs (logs, latency lists) go to
$WORK_ROOT/perf/<run>/<pattern>/.

Usage: perf/run_study.py [--jobs N] [--only SUBSTR] [--skip-ramulator] [--skip-rtl]
"""
import argparse
import concurrent.futures as cf
import csv
import json
import os
import pathlib
import re
import subprocess

# the junction, never the real path: its apostrophe (Winter'26) breaks bash (docs/env.md)
ROOT = pathlib.Path(os.environ.get("MC_ROOT", pathlib.Path.home() / "dv-tools" / "dram-controller-dv"))
WORK = pathlib.Path(os.environ.get("WORK_ROOT", pathlib.Path.home() / "dv-tools" / "work-mc")) / "perf"
BASH = r"C:\Program Files\Git\bin\bash.exe"
PATTERNS = ["seq", "rand", "stride", "mix", "hot"]

# name: (profile, env, plusargs). Baseline: DDR4, FR-FCFS, open page, BG-XOR, cap 256 on, postponement on.
B = ["+XOR"]
RUNS = {
    "base":        ("DDR4", {}, B),
    "fcfs":        ("DDR4", {}, B + ["+FCFS"]),
    "closed":      ("DDR4", {}, B + ["+CLOSED"]),
    "adaptive":    ("DDR4", {}, B + ["+ADAPT"]),
    "robaco":      ("DDR4", {}, []),
    "nocap":       ("DDR4", {}, B + ["+NOSTARVE"]),
    "oldest":      ("DDR4", {"VARIANT": "oldest"}, B),
    "nopostpone":  ("DDR4", {}, B + ["+NOPOSTPONE"]),
    "light":       ("DDR4", {}, B + ["+GAP=100"]),
    "lpddr4":      ("LPDDR4", {}, B),
    "lpddr4_refpb": ("LPDDR4", {}, B + ["+REFPB"]),
    "hbm2":        ("HBM2", {}, B),
    "hbm2_light":  ("HBM2", {}, B + ["+GAP=100"]),
    "lpddr4_light": ("LPDDR4", {}, B + ["+GAP=100"]),
    # Ramulator-matched: wide AXI port (not the bottleneck), no starvation cap, no refresh postponement
    "match_ddr4_xor":    ("DDR4", {"WIDE": "1"}, B + ["+NOSTARVE", "+NOPOSTPONE"]),
    "match_ddr4_robaco": ("DDR4", {"WIDE": "1"}, ["+NOSTARVE", "+NOPOSTPONE"]),
    "match_hbm2_xor":    ("HBM2", {"WIDE": "1"}, B + ["+NOSTARVE", "+NOPOSTPONE"]),
    "match_hbm2_robaco": ("HBM2", {"WIDE": "1"}, ["+NOSTARVE", "+NOPOSTPONE"]),
    "wide_ddr4":         ("DDR4", {"WIDE": "1"}, B),
    "wide_hbm2":         ("HBM2", {"WIDE": "1"}, B),
    # the one-factor sweep again with the cap off: at saturation the as-built cap hides every other factor
    "nc_closed":     ("DDR4", {}, B + ["+NOSTARVE", "+CLOSED"]),
    "nc_adaptive":   ("DDR4", {}, B + ["+NOSTARVE", "+ADAPT"]),
    "nc_robaco":     ("DDR4", {}, ["+NOSTARVE"]),
    "nc_nopostpone": ("DDR4", {}, B + ["+NOSTARVE", "+NOPOSTPONE"]),
    "nc_lpddr4":     ("LPDDR4", {}, B + ["+NOSTARVE"]),
    "nc_hbm2":       ("HBM2", {}, B + ["+NOSTARVE"]),
    # sweep 3: wide AXI port (not the bottleneck), cap off, so the scheduler and DRAM limits show
    "w_base":        ("DDR4", {"WIDE": "1"}, B + ["+NOSTARVE"]),
    "w_fcfs":        ("DDR4", {"WIDE": "1"}, B + ["+FCFS"]),
    "w_closed":      ("DDR4", {"WIDE": "1"}, B + ["+NOSTARVE", "+CLOSED"]),
    "w_adaptive":    ("DDR4", {"WIDE": "1"}, B + ["+NOSTARVE", "+ADAPT"]),
    "w_robaco":      ("DDR4", {"WIDE": "1"}, ["+NOSTARVE"]),
    "w_oldest":      ("DDR4", {"WIDE": "1", "VARIANT": "oldest"}, B),
    "w_fcfs_robaco": ("DDR4", {"WIDE": "1"}, ["+FCFS"]),
    # cross-check explanations (matched configuration, one more factor changed)
    "x_ddr4_ids":        ("DDR4", {"WIDE": "1"}, B + ["+NOSTARVE", "+NOPOSTPONE"]),
    "x_ddr4_robaco_ids": ("DDR4", {"WIDE": "1"}, ["+NOSTARVE", "+NOPOSTPONE"]),
    "x_hbm2_ids":        ("HBM2", {"WIDE": "1"}, B + ["+NOSTARVE", "+NOPOSTPONE"]),
    "x_hbm2_rfd16":      ("HBM2", {"WIDE": "1", "RFD": "16"}, B + ["+NOSTARVE", "+NOPOSTPONE"]),
}
# runs on other traces than the five patterns
RUN_PATTERNS = {"x_ddr4_ids": ["rand_rr"], "x_ddr4_robaco_ids": ["mix_stream"], "x_hbm2_ids": ["rand_rr"],
                "x_hbm2_rfd16": ["seq", "rand", "mix", "hot"]}
RAM_RUNS = [(p, m) for p in ("DDR4", "HBM2") for m in ("xor", "robaco")]
# Ramulator read-buffer sensitivity: (profile, mapping, pattern, read buffer entries)
RAM_RB = [("DDR4", "xor", "rand", rb) for rb in (4, 8, 32)] + [("HBM2", "xor", "rand", 8)]
# runs that log every DRAM command (mapping check, wasted activations)
CMD_CHECK = {("base", "rand"), ("robaco", "rand"), ("hbm2", "mix"), ("lpddr4", "stride"), ("base", "mix"),
             ("match_ddr4_xor", "mix"), ("match_ddr4_xor", "hot"), ("match_ddr4_xor", "rand"),
             ("match_ddr4_robaco", "mix"), ("match_hbm2_xor", "mix"), ("match_hbm2_robaco", "mix")}


def pct(v, q):
    v = sorted(v)
    return v[max(0, -(-len(v) * q // 100) - 1)] if v else 0


def run_rtl(name, pattern):
    prof, env, args = RUNS[name]
    out = WORK / name / pattern
    out.mkdir(parents=True, exist_ok=True)
    e = dict(os.environ, **env)
    if (name, pattern) in CMD_CHECK:
        e["CMD"] = "1"
    trace = ROOT / "perf" / "traces" / f"{prof}_{pattern}.trace"
    cmd = [BASH, str(ROOT / "scripts" / "run_perf.sh"), prof, trace.as_posix(), out.as_posix()] + args
    r = subprocess.run(cmd, cwd=ROOT, env=e, capture_output=True, text=True)
    log = (out / "run.log").read_text(errors="replace") if (out / "run.log").exists() else ""
    m = re.search(r"^PERF (.*)$", log, re.M)
    row = {"sim": "rtl", "run": name, "profile": prof, "pattern": pattern,
           "pass": int(r.returncode == 0 and "TB_RESULT: PASS" in log)}
    if m:
        for kv in m.group(1).split():
            k, v = kv.split("=")
            row[k] = v
        lat = [int(x) for x in (out / "lat.txt").read_text().split()] if (out / "lat.txt").exists() else []
        row["lat_mean"] = f"{sum(lat) / len(lat):.1f}" if lat else ""
        row["lat_p50"] = pct(lat, 50)
        row["lat_p99"] = pct(lat, 99)
    print(f"{'ok ' if row['pass'] else 'FAIL'} rtl {name:18s} {pattern:7s} bw {row.get('bw_pct', '?'):>6s}% "
          f"hit {row.get('hit', '?')} mean {row.get('lat_mean', '?')} p99 {row.get('lat_p99', '?')}", flush=True)
    return row


def wsl_path(p):
    p = pathlib.Path(p).as_posix()
    return f"/mnt/{p[0].lower()}{p[2:]}"


def run_ram(prof, mapping, pattern, rb=16):
    out_win = WORK / "ramulator"
    out_win.mkdir(parents=True, exist_ok=True)
    tag = "" if rb == 16 else f"_rb{rb}"
    js = f"{prof}_{pattern}_{mapping}{tag}.json"
    cmd = ["wsl", "-d", "Ubuntu", "-e", "bash", "-lc",
           f"docker run --rm -v {wsl_path(ROOT)}:/repo "
           f"-v {wsl_path(out_win)}:/out -w /repo mc-ramulator2:7bead6c "
           f"python3 perf/ramulator/replay.py {prof} perf/traces/{prof}_{pattern}.trace {mapping} /out/{js} {rb}"]
    r = subprocess.run(cmd, capture_output=True, text=True)
    p = out_win / js
    row = {"sim": "ramulator", "run": f"ram_{prof.lower()}_{mapping}{tag}", "profile": prof, "pattern": pattern,
           "pass": int(r.returncode == 0 and p.exists())}
    if p.exists():
        d = json.loads(p.read_text())
        served = d["num_read_reqs_served"] + d["num_write_reqs_served"]
        peak = d["burst_bytes"] / d["burst_clk"]
        bpc = served * d["burst_bytes"] / d["cycles"]
        row.update(reads=d["num_read_reqs_served"], writes=d["num_write_reqs_served"], cycles=d["cycles"],
                   hit=d["row_hits"], miss=d["row_misses"], conflict=d["row_conflicts"],
                   ref=d["num_maintenance_reqs_served"], fwd=d["num_read_reqs_forwarded"],
                   coalesced=d["num_write_reqs_coalesced"], bytes_per_cycle=f"{bpc:.4f}",
                   peak_bytes_per_cycle=f"{peak:.4f}", bw_pct=f"{100 * bpc / peak:.2f}",
                   lat_mean=f"{d['avg_read_latency']:.1f}")
    else:
        print(r.stdout[-2000:], r.stderr[-2000:])
    print(f"{'ok ' if row['pass'] else 'FAIL'} ram {row['run']:18s} {pattern:7s} bw {row.get('bw_pct', '?'):>6s}% "
          f"hit {row.get('hit', '?')} mean {row.get('lat_mean', '?')}", flush=True)
    return row


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--jobs", type=int, default=2)
    ap.add_argument("--only", default="")
    ap.add_argument("--skip-ramulator", action="store_true")
    ap.add_argument("--skip-rtl", action="store_true")
    a = ap.parse_args()
    rows = []
    if not a.skip_rtl:
        names = [n for n in RUNS if a.only in n]
        # build each (profile, variant, wide) once, serially, before running in parallel
        seen = set()
        for n in names:
            prof, env, _ = RUNS[n]
            key = (prof, env.get("VARIANT"), env.get("WIDE"))
            if key not in seen:
                seen.add(key)
                rows.append(run_rtl(n, RUN_PATTERNS.get(n, PATTERNS)[0]))
        todo = [(n, p) for n in names for p in RUN_PATTERNS.get(n, PATTERNS)
                if not any(r["run"] == n and r["pattern"] == p for r in rows)]
        with cf.ThreadPoolExecutor(a.jobs) as ex:
            rows += list(ex.map(lambda t: run_rtl(*t), todo))
    if not a.skip_ramulator:
        for prof, m in RAM_RUNS:
            for p in PATTERNS:
                rows.append(run_ram(prof, m, p))
        for prof, m, p, rb in RAM_RB:
            rows.append(run_ram(prof, m, p, rb))
    res = ROOT / "perf" / "results"
    res.mkdir(parents=True, exist_ok=True)
    path = res / "summary.csv"
    old = []
    if path.exists():
        with open(path, newline="") as f:
            old = [r for r in csv.DictReader(f)
                   if not any(r["sim"] == n["sim"] and r["run"] == n["run"] and r["pattern"] == n["pattern"]
                              for n in rows)]
    allrows = old + rows
    keys = []
    for r in allrows:
        keys += [k for k in r if k not in keys]
    with open(path, "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=keys, lineterminator="\n")
        w.writeheader()
        order = PATTERNS + ["rand_rr", "mix_stream"]
        w.writerows(sorted(allrows, key=lambda r: (r["sim"], r["run"], order.index(r["pattern"]))))
    bad = [r for r in rows if not int(r["pass"])]
    print(f"run_study: {len(rows)} runs, {len(bad)} failed; wrote {path}")


if __name__ == "__main__":
    main()
