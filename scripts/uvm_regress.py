#!/usr/bin/env python3
"""uvm_regress.py: run the UVM regression for one or more profiles and write the summary.

Usage:
    python scripts/uvm_regress.py [--profiles DDR4,LPDDR4,HBM2] [--jobs N] [--only TEST]
                                  [--list tb/uvm/testlist.txt] [--summary docs/regression_results.md]

Adapted from the MooresLab bridge's regress.py (test list with seeds and expectations, strict per-run
verdict from the run script, a GREEN / RED summary). Not carried over: the known-issue classification
(this design has no open bugs to waive).

Verdict of one run: the verdict of scripts/uvm_run.sh (PASS or FAIL). Expectation of an entry:
    expect=pass  every run PASS
    expect=fail  every run FAIL and its log reports a UVM_ERROR with the entry's tag (negative control:
                 the scoreboard really caught the injected fault)
The regression is GREEN only when every run meets its expectation. Results also go to
$WORK_ROOT/uvm_results.json, which scripts/cov_report.py uses to pick the passing runs.
"""
import argparse
import concurrent.futures as cf
import datetime
import json
import os
import re
import shlex
import subprocess
import sys
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
WORK = os.environ.get("WORK_ROOT", os.path.join(os.path.expanduser("~"), "dv-tools", "work-mc"))
BASH = os.environ.get("BASH_EXE", r"C:\Program Files\Git\bin\bash.exe")


def parse_list(path):
    entries = []
    with open(path, encoding="utf-8") as fh:
        for n, raw in enumerate(fh, 1):
            line = raw.split("#", 1)[0].strip()
            if not line:
                continue
            parts = shlex.split(line)
            e = {"test": parts[0], "seeds": 1, "expect": "pass", "tag": "", "profiles": "", "args": ""}
            rest = parts[1:]
            i = 0
            while i < len(rest):
                k, _, v = rest[i].partition("=")
                if k not in e:
                    sys.exit(f"{path}:{n}: unknown field {k}")
                if k == "args":            # everything after args= belongs to it
                    v = " ".join([v] + rest[i + 1:])
                    i = len(rest)
                e[k] = int(v) if k == "seeds" else v
                i += 1
            entries.append(e)
    return entries


def run_one(profile, e, seed):
    cmd = ["scripts/uvm_run.sh", profile, e["test"], str(seed)] + shlex.split(e["args"])
    t0 = time.time()
    p = subprocess.run([BASH, "-c", " ".join(shlex.quote(c) for c in cmd)], cwd=ROOT,
                       capture_output=True, text=True, encoding="utf-8", errors="replace")
    out = p.stdout.strip().splitlines()
    first = out[0] if out else "FAIL (no output)"
    verdict = "PASS" if first.startswith("PASS") else "FAIL"
    m = re.search(r"\((/[^)]*\.log)\)", first)
    log = m.group(1) if m else ""
    ok = verdict == "PASS"
    tag_seen = False
    if e["expect"] == "fail":
        logpath = log
        if logpath.startswith("/c/"):
            logpath = "C:/" + logpath[3:]
        try:
            text = open(logpath, encoding="utf-8", errors="replace").read()
            tag_seen = re.search(r"UVM_ERROR .*\[" + re.escape(e["tag"]) + r"\]", text) is not None
        except OSError:
            pass
        ok = verdict == "FAIL" and tag_seen
    return {"profile": profile, "test": e["test"], "args": e["args"], "seed": seed, "expect": e["expect"],
            "tag": e["tag"], "verdict": verdict, "meets": ok, "log": log, "secs": round(time.time() - t0, 1),
            "detail": "\n".join(out[1:4])}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--profiles", default="DDR4,LPDDR4,HBM2")
    ap.add_argument("--jobs", type=int, default=2)
    ap.add_argument("--only", default="")
    ap.add_argument("--list", default=os.path.join(ROOT, "tb", "uvm", "testlist.txt"))
    ap.add_argument("--resummarize", action="store_true",
                    help="rewrite the summary from the last run's uvm_results.json, without running")
    ap.add_argument("--summary", default=os.path.join(ROOT, "docs", "regression_results.md"))
    a = ap.parse_args()
    if a.resummarize:
        with open(os.path.join(WORK, "uvm_results.json"), encoding="utf-8") as fh:
            results = json.load(fh)
        green = all(r["meets"] for r in results)
        profs = [p for p in a.profiles.split(",") if any(r["profile"] == p for r in results)]
        write_summary(a.summary, results, green, profs)
        print(f"uvm_regress: summary rewritten from uvm_results.json ({len(results)} runs)")
        return
    entries = parse_list(a.list)
    jobs = []
    for prof in a.profiles.split(","):
        for e in entries:
            if a.only and e["test"] != a.only:
                continue
            if e["profiles"] and prof not in e["profiles"].split(","):
                continue
            for s in range(1, e["seeds"] + 1):
                jobs.append((prof, e, s))
    print(f"uvm_regress: {len(jobs)} runs, {a.jobs} at a time")
    results = []
    with cf.ThreadPoolExecutor(max_workers=a.jobs) as ex:
        futs = [ex.submit(run_one, *j) for j in jobs]
        for f in cf.as_completed(futs):
            r = f.result()
            results.append(r)
            mark = "ok " if r["meets"] else "BAD"
            print(f"{mark} {r['verdict']:4} {r['profile']:6} {r['test']} s{r['seed']} {r['args']} ({r['secs']} s)", flush=True)
            if not r["meets"] and r["detail"]:
                print("      " + r["detail"].replace("\n", "\n      "), flush=True)
    results.sort(key=lambda r: (r["profile"], r["test"], r["args"], r["seed"]))
    green = all(r["meets"] for r in results)
    with open(os.path.join(WORK, "uvm_results.json"), "w", encoding="utf-8") as fh:
        json.dump(results, fh, indent=1)
    if not a.only:
        write_summary(a.summary, results, green, a.profiles.split(","))
    print(f"uvm_regress: {'GREEN' if green else 'RED'} ({sum(r['meets'] for r in results)}/{len(results)} runs met their expectation)")
    sys.exit(0 if green else 1)


FINISH = re.compile(r"\$finish at ([0-9.]+)(fs|ps|ns|us|ms|s);")
SCALE_NS = {"fs": 1e-6, "ps": 1e-3, "ns": 1.0, "us": 1e3, "ms": 1e6, "s": 1e9}
CLK_NS = 10.0  # tb/uvm/mc_tb_pkg.sv CLK_PERIOD


def log_cycles(log):
    """Clock cycles simulated by one run, from Verilator's '$finish at <t>' line (0 if absent)."""
    if log.startswith("/c/"):
        log = "C:/" + log[3:]
    try:
        text = open(log, encoding="utf-8", errors="replace").read()
    except OSError:
        return 0
    m = FINISH.search(text)
    return int(float(m.group(1)) * SCALE_NS[m.group(2)] / CLK_NS) if m else 0


def write_summary(path, results, green, profiles):
    for r in results:
        if "cycles" not in r:
            r["cycles"] = log_cycles(r["log"])
    rows = {}
    for r in results:
        key = (r["test"], r["args"], r["expect"])
        d = rows.setdefault(key, {p: [0, 0] for p in profiles})
        d[r["profile"]][0] += r["meets"]
        d[r["profile"]][1] += 1
    secs = sum(r["secs"] for r in results)
    cyc = {p: sum(r["cycles"] for r in results if r["profile"] == p) for p in profiles}
    out = ["# UVM regression results", "",
           f"Generated by `scripts/uvm_regress.py` on {datetime.date.today().isoformat()}. "
           f"**{'GREEN' if green else 'RED'}**: {sum(r['meets'] for r in results)} of {len(results)} runs met their "
           f"expectation ({secs / 60:.0f} minutes of simulation).", "",
           f"Clock cycles simulated: {sum(cyc.values()):,} in total ("
           + ", ".join(f"{p} {cyc[p]:,}" for p in profiles)
           + "), from each log's `$finish` time at the 10 ns bench clock.", "",
           "Each cell: runs that met the expectation / runs. `expect=fail` rows are the scoreboard's negative "
           "control: each run must fail and report the named error tag.", "",
           "| Test | Arguments | Expect | " + " | ".join(profiles) + " |",
           "|---|---|---|" + "---|" * len(profiles)]
    for (t, args, exp), d in sorted(rows.items()):
        cells = [f"{d[p][0]}/{d[p][1]}" if d[p][1] else "-" for p in profiles]
        out.append(f"| {t} | `{args}` | {exp} | " + " | ".join(cells) + " |")
    out.append("")
    with open(path, "w", encoding="utf-8", newline="") as fh:
        fh.write("\n".join(out))


if __name__ == "__main__":
    main()
