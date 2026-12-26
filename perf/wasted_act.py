#!/usr/bin/env python3
"""wasted_act.py: count activations whose row was closed with no CAS to it, from a tb_perf command log
(CMD=1). Prints totals by what closed the row and what the bank did next.
Usage: perf/wasted_act.py <cmd.txt>"""
import collections
import sys


def analyse(path):
    lines = [l.split() for l in open(path)]
    lines = [[l[0].replace("CMD_", "")] + l[1:] for l in lines]
    open_row, used, by = {}, {}, collections.Counter()
    n_act = 0
    for i, (op, b, row, _col, _c) in enumerate(lines):
        b = int(b)
        if op == "ACT":
            n_act += 1
            open_row[b] = int(row)
            used[b] = False
        elif op in ("R", "W"):
            used[b] = True
        elif op in ("PRE", "PREA"):
            for k in ([b] if op == "PRE" else list(open_row)):
                if k in open_row and not used[k]:
                    nxt = next((l for l in lines[i + 1:] if l[0] in ("ACT", "CMD_ACT") and int(l[1]) == k), None)
                    same = nxt is not None and int(nxt[2]) == open_row[k]
                    by[(op, "reopened the same row" if same else "opened another row")] += 1
                open_row.pop(k, None)
    return n_act, by


if __name__ == "__main__":
    n, by = analyse(sys.argv[1])
    w = sum(by.values())
    print(f"ACT {n}, closed unused {w} ({100 * w / n:.1f} %)")
    for k, v in sorted(by.items()):
        print(f"  {k[0]:4s} then {k[1]}: {v}")
