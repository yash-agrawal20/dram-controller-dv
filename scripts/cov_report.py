#!/usr/bin/env python3
"""cov_report.py: merge the functional coverage of the passing UVM runs and write docs/coverage_report.md.

Input: $WORK_ROOT/uvm_results.json (from scripts/uvm_regress.py) and, for every passing expect=pass run,
the Verilator coverage database next to its log (<log>.dat). Covergroup bins are summed per profile.

Every bin that no run hit on a profile must be listed in EXPLAIN below with the reason it cannot be hit
there (a property of the profile's timing values, of the structure, or of the design); the script exits
non-zero if an unhit bin has no explanation, or if an explanation names a bin that was in fact hit (a
stale excuse).
"""
import collections
import json
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
WORK = os.environ.get("WORK_ROOT", os.path.join(os.path.expanduser("~"), "dv-tools", "work-mc"))
OUT = os.path.join(ROOT, "docs", "coverage_report.md")
PROFILES = ["DDR4", "LPDDR4", "HBM2"]

# (profile or "*", covergroup, coverpoint/cross, bin substring) -> reason
EXPLAIN = {}


def explain(profiles, cg, item, binname, reason):
    for p in (PROFILES if profiles == "*" else profiles.split(",")):
        EXPLAIN[(p, cg, item, binname)] = reason


# Timing-rule bins of cg_tight: bin t[i] is rule T(i+1), met at exactly its minimum gap. The reasons are
# those of the Stage 5 cover report (scripts/sva_report.py), which measured the smallest slack per rule.
def tight(profiles, rule, reason):
    explain(profiles, "cg_tight", "cp_rule", f"t[{int(rule[1:]) - 1}]", f"{rule}: {reason}")


NO_PB = "no per-bank refresh on this profile"
for r in ("T30", "T31", "T32", "T33"):
    tight("DDR4,HBM2", r, NO_PB)
explain("DDR4,HBM2", "cg_cmd_state", "cp_pair", "pair[8]", "REFpb: " + NO_PB)
explain("DDR4,HBM2", "cg_refresh", "cp_mode", "per_bank", NO_PB)
explain("DDR4,HBM2", "cg_refresh", "x_debt_mode", "per_bank", NO_PB)
for r in ("T10", "T11", "T12", "T13"):
    tight("LPDDR4", r, "no bank groups: the same-group (_L) / different-group split does not apply "
                       "(sva_report.md, not applicable)")
# cg_turn bins tt[0..3] = RD->WR same group, RD->WR different group, WR->RD same group, WR->RD different group
for b in ("tt[1]", "tt[3]"):
    explain("LPDDR4", "cg_turn", "cp_turn", b, "different-group turnaround: no bank groups, every turnaround is in "
                                               "the one group")
tight("*", "T25", "before a REF the controller closes open banks with PREA, so PREA -> REF (T26) binds; a REF "
                  "follows a single-bank PRE only through a later PREA, so the slack is at least 1 + tRPab - tRP "
                  "(sva_report.md)")
tight("*", "T27", "a REF after an RDA comes only from an opportunistic refresh, and the same bank's ACT -> REF "
                  "tRC (T24) or another bank's WRA (T28) ends later (sva_report.md)")
tight("*", "T23", "PREA comes only from all-bank refresh, which is committed once its PREA issues (D12): REF "
                  "always follows, so the next ACT waits for tRFC. Reached before the BUG-002 fix, when an "
                  "opportunistic refresh could be dropped after its PREA (sva_report.md)")
tight("HBM2", "T15", "tFAW = 15 < 4 x tRRD_S = 16: tRRD alone keeps any 5 ACTs 16 cycles apart (timing_rules.md)")
tight("LPDDR4", "T33", "REFpb -> REF needs both refresh modes in one run; the mode changes only while idle and "
                       "each run keeps one mode")


def winpath(p):
    return "C:/" + p[3:] if p.startswith("/c/") else p


def parse_dat(path, acc):
    for line in open(path, encoding="utf-8", errors="replace"):
        m = re.match(r"C '(.*)' (\d+)\s*$", line)
        if not m:
            continue
        kv = {}
        for field in m.group(1).split("\x01")[1:]:
            k, _, v = field.partition("\x02")
            kv[k] = v
        if not kv.get("page", "").startswith("v_covergroup") or kv.get("Bt") == "ignore":
            continue
        h = kv.get("h", "")
        _, _, rest = h.rpartition("::")
        parts = rest.split(".", 2)
        if len(parts) < 3:
            continue
        acc[tuple(parts)] += int(m.group(2))


def main():
    res = json.load(open(os.path.join(WORK, "uvm_results.json"), encoding="utf-8"))
    per = {p: collections.Counter() for p in PROFILES}
    nruns = collections.Counter()
    for r in res:
        if r["expect"] != "pass" or r["verdict"] != "PASS" or r["profile"] not in per:
            continue
        dat = winpath(r["log"])[:-4] + ".dat"
        if os.path.exists(dat):
            parse_dat(dat, per[r["profile"]])
            nruns[r["profile"]] += 1
    bins = sorted(set(k for p in PROFILES for k in per[p]))
    problems = []
    rows = []
    hit_tot = collections.Counter()
    n_tot = collections.Counter()
    for k in bins:
        cg, item, b = k
        cells = []
        for p in PROFILES:
            if nruns[p] == 0:
                cells.append("-")
                continue
            n = per[p].get(k, 0)
            why = next((v for (pp, c, it, bb), v in EXPLAIN.items() if pp == p and c == cg and it == item and bb in b), None)
            n_tot[p] += 1
            if n > 0:
                hit_tot[p] += 1
                cells.append(str(n))
                if why:
                    problems.append(f"{p} {cg}.{item}.{b}: hit {n} times but explained as unreachable")
            elif why:
                hit_tot[p] += 1          # explained: counts as closed
                cells.append("n/a")
            else:
                cells.append("**0**")
                problems.append(f"{p} {cg}.{item}.{b}: never hit and not explained")
        rows.append(f"| {cg} | {item} | {b} | " + " | ".join(cells) + " |")
    out = ["# Functional coverage report", "",
           "Generated by `scripts/cov_report.py` from the coverage databases of the passing runs of the UVM "
           "regression (`docs/regression_results.md`). A cell is the number of samples in the bin over all runs "
           "of that profile; `n/a` is a bin that cannot be hit on that profile, with the reason below; **0** "
           "would be an open hole.", "",
           "| Profile | Runs | Bins hit or explained |", "|---|---|---|"]
    for p in PROFILES:
        out.append(f"| {p} | {nruns[p]} | {hit_tot[p]} / {n_tot[p]} |")
    out += ["", "## Unreachable bins", "", "| Profiles | Covergroup | Item | Bin | Reason |", "|---|---|---|---|---|"]
    grouped = collections.defaultdict(list)
    for (p, cg, it, b), why in EXPLAIN.items():
        grouped[(cg, it, b, why)].append(p)
    for (cg, it, b, why), ps in sorted(grouped.items()):
        out.append(f"| {', '.join(ps)} | {cg} | {it} | {b} | {why} |")
    out += ["", "## All bins", "", "| Covergroup | Item | Bin | " + " | ".join(PROFILES) + " |",
            "|---|---|---|" + "---|" * len(PROFILES)] + rows + [""]
    with open(OUT, "w", encoding="utf-8", newline="") as fh:
        fh.write("\n".join(out))
    for p in problems:
        print("cov_report: " + p)
    print(f"cov_report: wrote {os.path.relpath(OUT, ROOT)}; " +
          ", ".join(f"{p} {hit_tot[p]}/{n_tot[p]}" for p in PROFILES) + f"; {len(problems)} problem(s)")
    sys.exit(1 if problems else 0)


if __name__ == "__main__":
    main()
