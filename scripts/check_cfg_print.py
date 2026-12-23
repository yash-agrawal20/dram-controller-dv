#!/usr/bin/env python3
"""Compare the "CFG k=v" lines printed by tb/smoke/cfg_smoke.sv with cfg/generated/<profile>.json.

Usage: python scripts/check_cfg_print.py <profile json> <simulation log>
Exit 0 only if every printed value matches and every timing parameter was printed.
"""
import json
import re
import sys

STRUCT_KEYS = {"N_BANKS": ("derived", "banks"), "N_BG": ("structure", "bank_groups"),
               "BL": ("structure", "bl"), "BURST_CLK": ("derived", "burst_clk"),
               "ADDR_BITS": ("derived", "addr_bits"), "AXI_BEATS": ("derived", "axi_beats")}


def main():
    cfg = json.load(open(sys.argv[1], encoding="utf-8"))
    seen = {}
    for line in open(sys.argv[2], encoding="utf-8", errors="replace"):
        if line.startswith("CFG "):
            for k, v in re.findall(r"(\w+)=(-?\d+)", line):
                seen[k] = int(v)
    bad = []
    for k, (sect, key) in STRUCT_KEYS.items():
        if seen.get(k) != cfg[sect][key]:
            bad.append(f"{k}: printed {seen.get(k)} expected {cfg[sect][key]}")
    for k, v in cfg["timing"].items():
        if seen.get(k) != v:
            bad.append(f"{k}: printed {seen.get(k)} expected {v}")
    if bad:
        print(f"MISMATCH {cfg['name']}: " + "; ".join(bad))
        sys.exit(1)
    print(f"OK {cfg['name']}: {len(seen)} values match")


if __name__ == "__main__":
    main()
