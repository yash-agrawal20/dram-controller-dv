#!/usr/bin/env python3
"""analyse.py: Stage 9 analysis. Reads perf/results/summary.csv (perf/run_study.py) and the raw run outputs,
checks the Python address mapping against the RTL, and writes
  perf/results/tables.md   every number docs/perf_report.md quotes
  perf/plots/*.png         the README charts
Usage: perf/analyse.py
"""
import collections
import csv
import pathlib
import sys

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt  # noqa: E402

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import mc_addr  # noqa: E402
import run_study  # noqa: E402
import wasted_act  # noqa: E402

ROOT = run_study.ROOT
WORK = run_study.WORK
PATTERNS = run_study.PATTERNS
RES = ROOT / "perf" / "results"
PLOTS = ROOT / "perf" / "plots"
# default categorical slots 1-3 (validated all-pairs on the light surface), text inks, surface
C1, C2, C3 = "#257de0", "#f47230", "#00b894"
INK, INK2, GRID = "#191919", "#666666", "#e6e6e6"

rows = list(csv.DictReader(open(RES / "summary.csv")))
R = {(r["sim"], r["run"], r["pattern"]): r for r in rows}
out = []


def get(run, pat, sim="rtl"):
    return R.get((sim, run, pat))


def hit_rate(r):
    h, m, c = (float(r[k]) for k in ("hit", "miss", "conflict"))
    return 100.0 * h / (h + m + c) if h + m + c else 0.0


def f(x, d=1):
    return f"{float(x):.{d}f}"


def lat_list(run, pat):
    p = WORK / run / pat / "lat.txt"
    return sorted(int(x) for x in p.read_text().split()) if p.exists() else []


# ---------------- address mapping check: Python decode == RTL CAS commands ----------------
out.append("## Address mapping check\n")
out.append("The CAS commands the bench logged (CMD=1) against perf/mc_addr.py decoding the same trace.\n")
out.append("| Run | Pattern | CAS on the bus | Matched | Trace reads not on the bus (forwarded) |")
out.append("|---|---|---|---|---|")
ok_all = True
for run, pat in sorted(run_study.CMD_CHECK):
    prof, _, args = run_study.RUNS[run]
    g = mc_addr.geometry(prof)
    want = collections.Counter()
    for line in open(ROOT / "perf" / "traces" / f"{prof}_{pat}.trace"):
        op, a, _ = line.split()
        bg, bank, row, col = mc_addr.decode(g, int(a, 16), "+XOR" in args)
        want[(op, (bg << g["bank_bits"]) | bank, row, col)] += 1
    got = collections.Counter()
    cmdf = WORK / run / pat / "cmd.txt"
    for line in open(cmdf):
        op, b, row, col, _ = line.split()
        if op in ("R", "W"):
            got[(op, int(b), int(row), int(col))] += 1
    extra = got - want
    missing = want - got
    fwd = int(get(run, pat)["fwd"])
    ok = not extra and sum(missing.values()) == fwd and all(k[0] == "R" for k in missing)
    ok_all &= ok
    out.append(f"| {run} | {pat} | {sum(got.values())} | {'yes' if ok else 'NO'} | {sum(missing.values())} (fwd counter {fwd}) |")
out.append("")


# ---------------- every run passed ----------------
n_rtl = sum(1 for r in rows if r["sim"] == "rtl")
n_ram = sum(1 for r in rows if r["sim"] == "ramulator")
bad = [r for r in rows if r["pass"] != "1"]
viol = sum(int(r.get("viol") or 0) for r in rows if r["sim"] == "rtl")
out.append(f"Runs: {n_rtl} RTL (every one checked by the DRAM model: {viol} violations in total), "
           f"{n_ram} Ramulator; {len(bad)} failed.\n")


def act_hit(r):
    """row-hit rate counted by activations: 1 - ACT / CAS (same definition as Ramulator's count at first command,
    up to rows opened and closed unused)"""
    cas = int(r["rdcas"]) + int(r["wrcas"])
    return 100.0 * (1 - int(r["act"]) / cas) if cas else 0.0


def table(title, configs, fn, note=""):
    out.append(f"### {title}\n")
    if note:
        out.append(note + "\n")
    out.append("| Configuration | " + " | ".join(PATTERNS) + " |")
    out.append("|---|" + "---|" * len(PATTERNS))
    for run, label in configs:
        out.append(f"| {label} | " + " | ".join(fn(get(run, p)) if get(run, p) else "-" for p in PATTERNS) + " |")
    out.append("")


METRICS = [("Bandwidth, % of DRAM peak", lambda r: f(r["bw_pct"])),
           ("Row-hit rate by the ROW_HIT counter, %", lambda r: f(hit_rate(r))),
           ("Row-hit rate by activations (1 - ACT/CAS), %", lambda r: f(act_hit(r))),
           ("Mean read latency, cycles (AR handshake to last R beat)", lambda r: r["lat_mean"]),
           ("99th-percentile read latency, cycles", lambda r: r["lat_p99"])]

# ---------------- sweep 1: as built ----------------
SWEEP = [("base", "baseline: FR-FCFS, open, BG-XOR, cap 256"), ("fcfs", "FCFS"), ("closed", "closed page"),
         ("adaptive", "adaptive page"), ("robaco", "RoBaCo mapping"), ("nocap", "cap off"),
         ("oldest", "cap variant: oldest first"), ("nopostpone", "no refresh postponement")]
out.append("## Sweep 1: one factor at a time from the as-built baseline (DDR4, 64-bit AXI port)\n")
for t, fn in METRICS:
    table(t, SWEEP, fn)

# ---------------- sweep 2: cap off ----------------
SWEEP2 = [("nocap", "baseline with cap off: FR-FCFS, open, BG-XOR"), ("fcfs", "FCFS"),
          ("nc_closed", "closed page"), ("nc_adaptive", "adaptive page"), ("nc_robaco", "RoBaCo mapping"),
          ("nc_nopostpone", "no refresh postponement")]
out.append("## Sweep 2: the same factors with the starvation cap off (DDR4, 64-bit AXI port)\n")
out.append("FCFS is head-of-line by definition, so its row is the same run as in sweep 1.\n")
for t, fn in METRICS:
    table(t, SWEEP2, fn)

# ---------------- sweep 3: wide port, cap off ----------------
SWEEP3 = [("w_base", "baseline: FR-FCFS, open, BG-XOR, cap off"), ("w_fcfs", "FCFS"), ("w_closed", "closed page"),
          ("w_adaptive", "adaptive page"), ("w_robaco", "RoBaCo mapping"),
          ("match_ddr4_xor", "no refresh postponement"), ("wide_ddr4", "cap as built (256)"),
          ("w_oldest", "cap variant: oldest first"), ("w_fcfs_robaco", "FCFS and RoBaCo (two factors)")]
out.append("## Sweep 3: wide AXI port (16 B per cycle each way, not the bottleneck), cap off (DDR4)\n")
for t, fn in METRICS:
    table(t, SWEEP3, fn)

# ---------------- the cap ----------------
out.append("## Starvation cap: as built, oldest-first variant, off (DDR4, 64-bit AXI port)\n")
out.append("| Pattern | BW % built / oldest / off | Mean built / oldest / off | p99 built / oldest / off | "
           "Max built / oldest / off | Cap events built / oldest |")
out.append("|---|---|---|---|---|---|")
for p in PATTERNS:
    a, b, c = get("base", p), get("oldest", p), get("nocap", p)
    out.append(f"| {p} | {f(a['bw_pct'])} / {f(b['bw_pct'])} / {f(c['bw_pct'])} | {a['lat_mean']} / {b['lat_mean']} / "
               f"{c['lat_mean']} | {a['lat_p99']} / {b['lat_p99']} / {c['lat_p99']} | {a['lat_max']} / {b['lat_max']} / "
               f"{c['lat_max']} | {a['starve']} / {b['starve']} |")
out.append("")

# ---------------- headline gains ----------------
out.append("## Headline comparisons (DDR4; sweep 3, wide port, cap off, unless named)\n")
out.append("| Comparison | " + " | ".join(PATTERNS) + " |")
out.append("|---|" + "---|" * len(PATTERNS))
for label, a, b, key, unit in [
        ("row-hit rate by activations, FR-FCFS minus FCFS, BG-XOR (points)", "w_base", "w_fcfs", act_hit, ""),
        ("row-hit rate by activations, FR-FCFS minus FCFS, RoBaCo (points)", "w_robaco", "w_fcfs_robaco", act_hit, ""),
        ("bandwidth, FR-FCFS / FCFS, BG-XOR", "w_base", "w_fcfs", lambda r: float(r["bw_pct"]), "x"),
        ("bandwidth, FR-FCFS / FCFS, RoBaCo", "w_robaco", "w_fcfs_robaco", lambda r: float(r["bw_pct"]), "x"),
        ("bandwidth, BG-XOR / RoBaCo", "w_base", "w_robaco", lambda r: float(r["bw_pct"]), "x"),
        ("bandwidth, open / closed page", "w_base", "w_closed", lambda r: float(r["bw_pct"]), "x"),
        ("bandwidth, postponement on / off", "w_base", "match_ddr4_xor", lambda r: float(r["bw_pct"]), "x"),
        ("bandwidth, cap off / cap as built (wide port)", "w_base", "wide_ddr4", lambda r: float(r["bw_pct"]), "x"),
        ("bandwidth, cap off / cap as built (64-bit port)", "nocap", "base", lambda r: float(r["bw_pct"]), "x"),
        ("p99 latency, cap as built / cap off (64-bit port)", "base", "nocap", lambda r: float(r["lat_p99"]), "x"),
        ("max latency, oldest-first / cap off (wide port)", "w_oldest", "w_base", lambda r: float(r["lat_max"]), "x")]:
    cells = []
    for p in PATTERNS:
        ra, rb = get(a, p), get(b, p)
        if not (ra and rb):
            cells.append("-")
            continue
        va, vb = key(ra), key(rb)
        cells.append(f"{va - vb:+.1f}" if unit == "" else (f"{va / vb:.2f}x" if vb else "-"))
    out.append(f"| {label} | " + " | ".join(cells) + " |")
out.append("")

# ---------------- profiles ----------------
out.append("## Profiles (64-bit AXI port)\n")
out.append("The AXI-port ceiling: R and W each move 8 B per cycle, in parallel; the DRAM data bus is shared.\n")
out.append("| Profile | Cap | Pattern | BW % of DRAM peak | AXI-port ceiling % | Row-hit % (ACT) | Mean | p99 | "
           "Refreshes | Postponed |")
out.append("|---|---|---|---|---|---|---|---|---|---|")
for run, prof, cap in [("base", "DDR4", "built"), ("nocap", "DDR4", "off"), ("lpddr4", "LPDDR4", "built"),
                       ("nc_lpddr4", "LPDDR4", "off"), ("lpddr4_refpb", "LPDDR4 per-bank ref", "built"),
                       ("hbm2", "HBM2", "built"), ("nc_hbm2", "HBM2", "off")]:
    g = mc_addr.geometry(prof.split()[0])
    dram_bpc = g["burst_bytes"] / g["burst_clk"]
    for p in PATTERNS:
        r = get(run, p)
        if not r:
            continue
        rd, wr = int(r["reads"]), int(r["writes"])
        axi_cycles = max(rd, wr) * g["burst_bytes"] / 8
        ceil = min(100.0, 100.0 * (rd + wr) * g["burst_bytes"] / axi_cycles / dram_bpc)
        out.append(f"| {prof} | {cap} | {p} | {f(r['bw_pct'])} | {ceil:.0f} | {f(act_hit(r))} | {r['lat_mean']} | "
                   f"{r['lat_p99']} | {r['ref']} | {r['postponed']} |")
out.append("")

# ---------------- light load ----------------
out.append("## Light load (+GAP=100: one request at a time), read latency in cycles\n")
out.append("| Profile | Pattern | min | p50 | mean | p99 | max | Row-hit % (ACT) |")
out.append("|---|---|---|---|---|---|---|---|")
for run, prof in [("light", "DDR4"), ("lpddr4_light", "LPDDR4"), ("hbm2_light", "HBM2")]:
    for p in PATTERNS:
        r = get(run, p)
        if not r:
            continue
        L = lat_list(run, p)
        out.append(f"| {prof} | {p} | {L[0] if L else '-'} | {r['lat_p50']} | {r['lat_mean']} | {r['lat_p99']} | "
                   f"{r['lat_max']} | {f(act_hit(r))} |")
out.append("")
out.append("Closed-form DRAM latency (docs/dram_notes.md), command to last data beat: hit = CL + burst, "
           "miss = tRCD + CL + burst, conflict = tRP + tRCD + CL + burst; and tRFC:\n")
out.append("| Profile | hit | miss | conflict | tRFC |")
out.append("|---|---|---|---|---|")
for prof in ("DDR4", "LPDDR4", "HBM2"):
    g = mc_addr.geometry(prof)
    t = g["timing"]
    h = t["CL"] + g["burst_clk"]
    out.append(f"| {prof} | {h} | {h + t['tRCD_RD']} | {h + t['tRCD_RD'] + t['tRP']} | {t['tRFC']} |")
out.append("")

# ---------------- cross-check ----------------
out.append("## Cross-check against Ramulator 2.1 (same traces, same DRAM coordinates)\n")
out.append("mc_lite 'matched' runs: wide AXI port, cap off, no postponement. 'As built': 64-bit port, cap on, "
           "postponement on (BG-XOR only).\n")
out.append("| Profile | Map | Pattern | Row-hit % mc_lite ACT / counter / Ramulator | BW % mc_lite / Ramulator | "
           "BW % as built | Mean read lat mc_lite / Ramulator | Refreshes mc_lite / Ramulator |")
out.append("|---|---|---|---|---|---|---|---|")
xc = []
for prof, m in run_study.RAM_RUNS:
    for p in PATTERNS:
        a = get(f"match_{prof.lower()}_{m}", p)
        b = get(f"ram_{prof.lower()}_{m}", p, "ramulator")
        built = get("base" if prof == "DDR4" else "hbm2", p) if m == "xor" else None
        if not (a and b):
            continue
        dh = act_hit(a) - hit_rate(b)
        db = float(a["bw_pct"]) - float(b["bw_pct"])
        xc.append((prof, m, p, dh, db))
        out.append(f"| {prof} | {m} | {p} | {f(act_hit(a))} / {f(hit_rate(a))} / {f(hit_rate(b))} | "
                   f"{f(a['bw_pct'])} / {f(b['bw_pct'])} | {f(built['bw_pct']) if built else '-'} | "
                   f"{a['lat_mean']} / {b['lat_mean']} | {a['ref']} / {b['ref']} |")
out.append("")
if xc:
    out.append(f"Largest gaps (activation-based hit rate): row-hit {max(abs(x[3]) for x in xc):.1f} points, "
               f"bandwidth {max(abs(x[4]) for x in xc):.1f} points of peak.\n")

out.append("## Gap explanations: one factor changed in the matched configuration\n")
out.append("| Case | mc_lite matched | Changed | mc_lite after the change | Ramulator |")
out.append("|---|---|---|---|---|")
for label, base_run, pat, run, pat2, ram_run in [
        ("DDR4 rand, BW %", "match_ddr4_xor", "rand", "x_ddr4_ids", "rand_rr", "ram_ddr4_xor"),
        ("HBM2 rand, BW %", "match_hbm2_xor", "rand", "x_hbm2_ids", "rand_rr", "ram_hbm2_xor"),
        ("HBM2 seq, BW %", "match_hbm2_xor", "seq", "x_hbm2_rfd16", "seq", "ram_hbm2_xor"),
        ("HBM2 rand, BW %", "match_hbm2_xor", "rand", "x_hbm2_rfd16", "rand", "ram_hbm2_xor"),
        ("HBM2 mix, BW %", "match_hbm2_xor", "mix", "x_hbm2_rfd16", "mix", "ram_hbm2_xor"),
        ("HBM2 hot, BW %", "match_hbm2_xor", "hot", "x_hbm2_rfd16", "hot", "ram_hbm2_xor")]:
    a, b, c = get(base_run, pat), get(run, pat2), get(ram_run, pat, "ramulator")
    what = "IDs round-robin instead of random" if "ids" in run else "16 read-return credits instead of 8"
    if a and b and c:
        out.append(f"| {label} | {f(a['bw_pct'])} | {what} | {f(b['bw_pct'])} | {f(c['bw_pct'])} |")
a, b, c = get("match_ddr4_robaco", "mix"), get("x_ddr4_robaco_ids", "mix_stream"), get("ram_ddr4_robaco", "mix", "ramulator")
if a and b and c:
    out.append(f"| DDR4 RoBaCo mix, row-hit % by ACT | {f(act_hit(a))} | one ID per stream | {f(act_hit(b))} | "
               f"{f(hit_rate(c))} |")
out.append("")
out.append("Ramulator read-buffer sensitivity (random reads, BG-XOR), bandwidth % of peak:\n")
out.append("| Profile | 4 | 8 | 16 | 32 | mc_lite matched (16 entries) | mc_lite, IDs round-robin |")
out.append("|---|---|---|---|---|---|---|")
for prof in ("DDR4", "HBM2"):
    cells = []
    for rb in (4, 8, 16, 32):
        r = get(f"ram_{prof.lower()}_xor" + ("" if rb == 16 else f"_rb{rb}"), "rand", "ramulator")
        cells.append(f(r["bw_pct"]) if r else "-")
    a = get(f"match_{prof.lower()}_xor", "rand")
    b = get(f"x_{prof.lower()}_ids", "rand_rr")
    out.append(f"| {prof} | " + " | ".join(cells) + f" | {f(a['bw_pct'])} | {f(b['bw_pct'])} |")
out.append("")

# ---------------- wasted activations ----------------
out.append("## Activations closed with no access to the row (from the command logs)\n")
out.append("| Run | Pattern | ACT | Closed unused | % | by PRE | by refresh PREA |")
out.append("|---|---|---|---|---|---|---|")
for run, pat in sorted(run_study.CMD_CHECK):
    cmdf = WORK / run / pat / "cmd.txt"
    if not cmdf.exists():
        continue
    n_act, by = wasted_act.analyse(cmdf)
    w = sum(by.values())
    pre = sum(v for k, v in by.items() if k[0] == "PRE")
    out.append(f"| {run} | {pat} | {n_act} | {w} | {100 * w / n_act:.1f} | {pre} | {w - pre} |")
out.append("")

# ---------------- wide port, as built ----------------
out.append("## Wide-port runs with the as-built policy (cap on, postponement on)\n")
out.append("| Profile | Pattern | BW % | Row-hit % (ACT) | Mean | p99 |")
out.append("|---|---|---|---|---|---|")
for run, prof in [("wide_ddr4", "DDR4"), ("wide_hbm2", "HBM2")]:
    for p in PATTERNS:
        r = get(run, p)
        if r:
            out.append(f"| {prof} | {p} | {f(r['bw_pct'])} | {f(act_hit(r))} | {r['lat_mean']} | {r['lat_p99']} |")
out.append("")

(RES / "tables.md").write_text("# Stage 9 tables (generated by perf/analyse.py)\n\n" + "\n".join(out) + "\n",
                              encoding="utf-8", newline="\n")

# ---------------- plots (static PNG, light surface) ----------------
PLOTS.mkdir(parents=True, exist_ok=True)
plt.rcParams.update({"font.size": 10, "axes.edgecolor": INK2, "axes.labelcolor": INK, "xtick.color": INK2,
                     "ytick.color": INK2, "axes.spines.top": False, "axes.spines.right": False,
                     "axes.titlesize": 11, "axes.titleweight": "bold", "axes.titlecolor": INK})


def grouped(ax, series, ylabel, title, ymax=None):
    n = len(series)
    w = 0.8 / n
    for k, (label, color, vals) in enumerate(series):
        xs = [i - 0.4 + w * (k + 0.5) for i in range(len(PATTERNS))]
        ax.bar(xs, vals, w * 0.9, color=color, label=label, zorder=2)   # gap between adjacent bars
    ax.set_xticks(range(len(PATTERNS)), PATTERNS)
    ax.set_ylabel(ylabel)
    ax.set_title(title, loc="left")
    ax.yaxis.grid(True, color=GRID, zorder=0)
    if ymax:
        ax.set_ylim(0, ymax)
    ax.legend(frameon=False, ncol=n, loc="upper left", bbox_to_anchor=(0, -0.1), labelcolor=INK)


bw = lambda run: [float(get(run, p)["bw_pct"]) for p in PATTERNS]  # noqa: E731
fig, axs = plt.subplots(1, 2, figsize=(11, 4.4), sharey=True)
SER = [("FR-FCFS, cap as built", C1), ("FR-FCFS, cap off", C2), ("FCFS", C3)]
for ax, runs, title in [(axs[0], ("base", "nocap", "fcfs"), "As built: 64-bit AXI port"),
                        (axs[1], ("wide_ddr4", "w_base", "w_fcfs"), "Wide AXI port (16 B per cycle)")]:
    w = 0.8 / 3
    for k, ((label, color), run) in enumerate(zip(SER, runs)):
        xs = [i - 0.4 + w * (k + 0.5) for i in range(len(PATTERNS))]
        ax.bar(xs, bw(run), w * 0.9, color=color, label=label, zorder=2)
    ax.set_xticks(range(len(PATTERNS)), PATTERNS)
    ax.set_title(title, loc="left")
    ax.yaxis.grid(True, color=GRID, zorder=0)
    ax.set_ylim(0, 100)
axs[0].set_ylabel("% of DRAM peak")
axs[0].axhline(50, color=INK2, lw=1, ls="--", zorder=1)
axs[0].text(len(PATTERNS) - 0.45, 51, "port ceiling, read-only", ha="right", va="bottom", color=INK2, fontsize=9)
fig.legend(*axs[0].get_legend_handles_labels(), frameon=False, ncol=3, loc="lower center", labelcolor=INK)
fig.suptitle("DDR4-2400 bandwidth at saturation (BG-XOR mapping, open page)", x=0.01, ha="left",
             fontweight="bold", color=INK)
fig.tight_layout(rect=(0, 0.07, 1, 1))
fig.savefig(PLOTS / "bandwidth_by_policy.png", dpi=150)
plt.close(fig)

fig, ax = plt.subplots(figsize=(7.5, 4))
for run, label, color, ls in [("base", "cap as built", C1, "-"), ("nocap", "cap off", C3, "-"),
                              ("oldest", "oldest-first variant (= cap off)", C2, (0, (4, 3)))]:
    L = lat_list(run, "rand")
    if L:
        ax.plot(L, [100.0 * (i + 1) / len(L) for i in range(len(L))], color=color, lw=2, ls=ls, label=label)
ax.set_xscale("log")
ax.set_xlabel("read latency, cycles (log scale)")
ax.set_ylabel("% of reads")
ax.set_title("DDR4-2400 read latency CDF, random reads at saturation", loc="left")
ax.yaxis.grid(True, color=GRID)
ax.xaxis.grid(True, color=GRID, which="major")
ax.legend(frameon=False, loc="upper left", labelcolor=INK)
fig.tight_layout()
fig.savefig(PLOTS / "latency_cdf_cap.png", dpi=150)
plt.close(fig)

fig, axs = plt.subplots(1, 2, figsize=(10, 4))
grouped(axs[0], [("mc_lite (matched)", C1, [act_hit(get("match_ddr4_robaco", p)) for p in PATTERNS]),
                 ("Ramulator 2.1", C2, [hit_rate(get("ram_ddr4_robaco", p, "ramulator")) for p in PATTERNS])],
        "% of requests", "Row-hit rate (by activations)", 100)
grouped(axs[1], [("mc_lite (matched)", C1, bw("match_ddr4_robaco")),
                 ("Ramulator 2.1", C2, [float(get("ram_ddr4_robaco", p, "ramulator")["bw_pct"]) for p in PATTERNS])],
        "% of DRAM peak", "Bandwidth", 100)
fig.suptitle("DDR4-2400, RoBaCo mapping: mc_lite against Ramulator 2.1 on the same traces", x=0.01, ha="left",
             fontweight="bold", color=INK)
fig.tight_layout()
fig.savefig(PLOTS / "ramulator_crosscheck.png", dpi=150)
plt.close(fig)

print(f"analyse: mapping check {'PASS' if ok_all else 'FAIL'}; wrote {RES / 'tables.md'} and 3 plots in {PLOTS}")
sys.exit(0 if ok_all and not bad else 1)
