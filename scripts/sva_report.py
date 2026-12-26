"""sva_report.py: Stage 5 assertion and cover report from the bench logs.

Reads every passing run log of the Stage 4 bench (work-mc/lite_<P>/run_*.log) and of the Stage 2 bench
(work-mc/basic_<P>[_model]/run_*.log), skipping fault-injection runs, and sums the SVA_STAT lines that the
checkers print at the end of each run. Writes docs/sva_report.md: per rule and profile, how often the rule was
checked, failures (must be 0), cover hits (the command issued at exactly the minimum gap, for timing rules),
and the smallest slack seen. Every cover not reached in a profile must have an explanation in NOTES, or the
script exits non-zero.

Usage: .venv/Scripts/python.exe scripts/sva_report.py [--work <dir>] [--out docs/sva_report.md]
"""
import argparse
import glob
import os
import re
import sys

PROFILES = ["DDR4", "LPDDR4", "HBM2"]
RULES = ([f"T{i:02d}" for i in range(1, 34)] + ["D01", "D02", "D03"] + [f"S0{i}" for i in range(1, 7)]
         + ["C01", "C02", "C03", "C04", "C05", "C06", "C07", "C08", "C09"])

# Rules that do not apply to a profile (no trigger is possible).
NA = {
    "LPDDR4": {"T10": "no bank groups: same-group (_L) rules not checked",
               "T11": "no bank groups", "T12": "no bank groups", "T13": "no bank groups"},
    "DDR4": {r: "no per-bank refresh on this profile" for r in ["T30", "T31", "T32", "T33"]},
    "HBM2": {r: "no per-bank refresh on this profile" for r in ["T30", "T31", "T32", "T33"]},
}
NA["DDR4"]["S04"] = "no per-bank refresh: any REFpb would be the violation"
NA["HBM2"]["S04"] = "no per-bank refresh: any REFpb would be the violation"
NA["DDR4"]["C07"] = "no per-bank refresh: every REF refreshes every bank, and C01 bounds the REFs"
NA["HBM2"]["C07"] = "no per-bank refresh: every REF refreshes every bank, and C01 bounds the REFs"

# Why a cover is not reached by the controller in a profile. Filled from the measured minimum slack;
# every entry names the rule or design decision that keeps the gap above the minimum. Key (profile, rule);
# profile None = every profile.
NOTES = {
    (None, "T23"): "unreachable by design: PREA is issued only by all-bank refresh, and once issued the refresh is "
                   "committed (D12): REF always follows, so the next ACT waits for tRFC, never just tRPab. The "
                   "Stage 6 UVM regression did reach T23 before the fix, through BUG-002 (an opportunistic "
                   "refresh dropped after its PREA).",
    ("HBM2", "T15"): "unreachable by the timing values, as timing_rules.md notes: tFAW = 15 < 4 x tRRD_S = 16, "
                     "so tRRD (T14) alone keeps any 5 ACTs at least 16 cycles apart. The smallest slack is exactly "
                     "16 - 15 = 1. (On LPDDR4, tFAW = 4 x tRRD_S, so the cover is reached when T14 is tight too.)",
    ("LPDDR4", "T33"): "REFpb -> REF needs both refresh modes in one run. The mode is set in CTRL, only while idle, "
                       "and every run keeps one mode, so no REF ever has a REFpb before it (no slack recorded).",
    (None, "T25"): "before a REF the controller closes any open bank with PREA, so PREA -> REF (T26, tRPab >= tRP "
                   "on every profile) binds and its cover is reached on most REFs. A REF follows a single-bank PRE "
                   "only through a PREA issued at least one cycle after that PRE, so T25's slack is at least "
                   "1 + tRPab - tRP (1 / 6 / 1 on DDR4 / LPDDR4 / HBM2; LPDDR4 shows exactly 6). A slack of 0 would "
                   "need the refresh to become owed within tRP of a PRE that closed the last open bank, with no "
                   "request queued.",
    (None, "T27"): "a REF after an RDA comes only from an opportunistic refresh (owed, nothing queued): an urgent "
                   "refresh holds requests back and closes open banks with PREA, so no RDA precedes it. The RDA "
                   "is then the last request served, issued as soon as its bank allowed, and the same bank's "
                   "ACT -> REF tRC (T24) ends later than RDA + tRTP + tRP: by tRC - tRCD_RD - tRTP - tRP = "
                   "14 / 25 / 15 cycles on DDR4 / LPDDR4 / HBM2 for the same bank. Smaller slacks come from an "
                   "RDA to one bank with the REF held by another bank's ACT (T24) or WRA (T28).",
    (None, "D03"): "unreachable on every profile by the timing values: a read-to-write turnaround with no idle "
                   "cycle needs WR exactly CL + burst - CWL after the RD (8 / 22 / 11 cycles on DDR4 / LPDDR4 / "
                   "HBM2), but tRTW (T19) is 10 / 26 / 15, so at least 2 / 4 / 4 idle cycles remain; write-to-read "
                   "leaves at least CL + tWTR_S idle cycles. D03 is the redundant check timing_rules.md describes; "
                   "the turnaround boundary itself is the T19 and T18 / T13 covers, which are reached.",
}

STAT = re.compile(r"^SVA_STAT (\w+) trig (\d+) fail (\d+) cover (\d+) minslack (\S+)")
MAXW = re.compile(r"^SVA_STAT C02 max_wait (\d+) cap (\d+)")
MAXD = re.compile(r"^SVA_STAT C01 max_debt (\d+)")
MAXG = re.compile(r"^SVA_STAT C07 max_gap (\d+) trefipb (\d+)")


def collect(work):
    agg = {p: {r: {"trig": 0, "fail": 0, "cover": 0, "min": None} for r in RULES} for p in PROFILES}
    runs = {p: {"lite": 0, "basic": 0, "basic_model": 0} for p in PROFILES}
    extra = {p: {"over_cap": None, "max_debt": 0, "max_gap": 0.0} for p in PROFILES}
    bad = []
    for p in PROFILES:
        for kind, pat in (("lite", f"lite_{p}"), ("basic", f"basic_{p}"), ("basic_model", f"basic_{p}_model")):
            for log in sorted(glob.glob(os.path.join(work, pat, "run_*.log"))):
                if "INJECT" in os.path.basename(log):
                    continue
                with open(log, encoding="utf-8", errors="replace") as f:
                    text = f.read()
                if "SVA_STAT" not in text:
                    continue
                if "TB_RESULT: PASS" not in text:
                    bad.append(log)
                    continue
                runs[p][kind] += 1
                for line in text.splitlines():
                    m = STAT.match(line)
                    if m and m.group(1) in agg[p]:
                        a = agg[p][m.group(1)]
                        a["trig"] += int(m.group(2))
                        a["fail"] += int(m.group(3))
                        a["cover"] += int(m.group(4))
                        if m.group(5) != "-":
                            v = int(m.group(5))
                            a["min"] = v if a["min"] is None else min(a["min"], v)
                    m = MAXW.match(line)
                    if m and int(m.group(1)) > 0:
                        over = int(m.group(1)) - int(m.group(2))
                        cur = extra[p]["over_cap"]
                        extra[p]["over_cap"] = over if cur is None else max(cur, over)
                    m = MAXD.match(line)
                    if m:
                        extra[p]["max_debt"] = max(extra[p]["max_debt"], int(m.group(1)))
                    m = MAXG.match(line)
                    if m and int(m.group(2)) > 0:
                        extra[p]["max_gap"] = max(extra[p]["max_gap"], int(m.group(1)) / int(m.group(2)))
    return agg, runs, extra, bad


def cell(a, p, r):
    if r in NA.get(p, {}):
        return "n/a"
    s = f"{a['cover']} / {a['trig']}"
    if a["min"] is not None:
        s += f", min {a['min']}"
    if a["fail"]:
        s = f"**{a['fail']} FAIL** " + s
    return s


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--work", default=os.environ.get("WORK_ROOT", os.path.expanduser("~/dv-tools/work-mc")))
    ap.add_argument("--out", default="docs/sva_report.md")
    args = ap.parse_args()
    agg, runs, extra, bad = collect(args.work)

    missing, fails = [], []
    for p in PROFILES:
        for r in RULES:
            a = agg[p][r]
            if a["fail"]:
                fails.append(f"{p} {r}")
            if r in NA.get(p, {}):
                continue
            if a["cover"] == 0 and (p, r) not in NOTES and (None, r) not in NOTES:
                missing.append((p, r, a))

    out = []
    out.append("# SVA checker report (Stage 5)\n")
    out.append("Generated by `scripts/sva_report.py` from the bench logs; do not edit by hand. "
               "The checker is described in [sva_checker.md](sva_checker.md).\n")
    out.append("Runs counted (passing runs, fault injection excluded):\n")
    out.append("| Profile | Stage 4 bench (`mc_lite`) | Stage 2 bench, stub | Stage 2 bench, model |")
    out.append("|---|---|---|---|")
    for p in PROFILES:
        out.append(f"| {p} | {runs[p]['lite']} | {runs[p]['basic']} | {runs[p]['basic_model']} |")
    out.append("")
    out.append("Each cell: **cover hits / times the rule was checked**, and for timing rules the smallest slack seen "
               "(cycles above the minimum gap; 0 = the controller issued the command at exactly the minimum). "
               "A timing rule's cover is that slack-0 case. State and data rules cover their trigger, except "
               "S05 (init completes), S06 (the highest bank index), C04 (an MRS, the highest encoding), "
               "D01/D02 (two bursts back to back on the data bus), D03 (read/write turnaround with no idle "
               "cycle), C01 (debt reaches 8), C02 (a request served by the cap), C05 (a read released ahead of a "
               "younger read of the same ID), C06 (a request held back by an urgent refresh), C07 (a bank waited more "
               "than N_BANKS + 4 per-bank intervals), C08 (a CAS picked over a ready ACT or PRE), C09 (a read and a "
               "write queued in the same cycle).\n")
    out.append(f"Assertion failures in counted runs: **{len(fails)}**" + (f" ({', '.join(fails)})" if fails else "") + ".\n")
    out.append("| Rule | " + " | ".join(PROFILES) + " |")
    out.append("|---|" + "---|" * len(PROFILES))
    for r in RULES:
        out.append(f"| {r} | " + " | ".join(cell(agg[p][r], p, r) for p in PROFILES) + " |")
    out.append("")
    out.append("Controller measurements (cap on runs): longest wait of the oldest request beyond STARVE_CAP, and the "
               "largest refresh debt; per-bank mode: the longest time a bank went unrefreshed, in tREFIpb "
               "(C07 allows N_BANKS + 10 = 18).\n")
    out.append("| Profile | max wait - cap | max refresh debt | max per-bank refresh gap |")
    out.append("|---|---|---|---|")
    for p in PROFILES:
        oc = extra[p]["over_cap"]
        mg = extra[p]["max_gap"]
        out.append(f"| {p} | {oc if oc is not None else '-'} | {extra[p]['max_debt']} | "
                   + (f"{mg:.1f}" if mg else "-") + " |")
    out.append("")
    out.append("## Covers the controller does not reach\n")
    any_note = False
    for p in PROFILES:
        for r in RULES:
            if r in NA.get(p, {}) or agg[p][r]["cover"]:
                continue
            note = NOTES.get((p, r), NOTES.get((None, r)))
            if note:
                any_note = True
                mn = agg[p][r]["min"]
                out.append(f"- **{r}, {p}** (checked {agg[p][r]['trig']} times"
                           + (f", smallest slack {mn}" if mn is not None else "") + f"): {note}")
    if not any_note:
        out.append("None: every applicable cover is reached in every profile.")
    out.append("")
    out.append("## Not applicable\n")
    for p in PROFILES:
        for r, why in NA.get(p, {}).items():
            out.append(f"- {r}, {p}: {why}.")
    out.append("")

    with open(args.out, "w", encoding="utf-8", newline="") as f:
        f.write("\n".join(out))
    print(f"wrote {args.out}: {sum(sum(v.values()) for v in runs.values())} runs, {len(fails)} rule(s) failing, "
          f"{len(missing)} unexplained unreached cover(s)")
    for p, r, a in missing:
        print(f"  UNEXPLAINED {p} {r}: checked {a['trig']}, min slack {a['min']}")
    for b in bad:
        print(f"  skipped failing run: {b}")
    return 1 if (missing or fails) else 0


if __name__ == "__main__":
    sys.exit(main())
