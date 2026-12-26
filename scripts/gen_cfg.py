#!/usr/bin/env python3
"""gen_cfg.py: the single source of truth for the three DRAM profiles (plan decision P1).

Reads cfg/<profile>.yaml, checks every value and the rules between them, then writes:
  rtl/mc_cfg_pkg.sv          SystemVerilog package; the profile is chosen at compile time with
                             +define+MC_PROFILE_LPDDR4 or +define+MC_PROFILE_HBM2 (default DDR4)
  cfg/generated/<name>.json  the same numbers for the testbench, formal and Python scripts
  docs/timing_table.md       side-by-side table with sources and DRAMSim3 differences

Usage:  python scripts/gen_cfg.py [--check]
  --check  regenerate in memory and fail if any committed output differs (used by the regression)
"""
import argparse
import json
import math
import os
import sys

import yaml

ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
PROFILES = [  # (yaml file, define that selects it, profile id)
    ("ddr4_2400.yaml", None, 0),
    ("lpddr4_3200.yaml", "MC_PROFILE_LPDDR4", 1),
    ("hbm2.yaml", "MC_PROFILE_HBM2", 2),
    ("formal.yaml", "MC_PROFILE_FORMAL", 3),     # Stage 8 reduced configuration, formal only
]
TIMING = ["CL", "CWL", "tRCD_RD", "tRCD_WR", "tRP", "tRPab", "tRAS", "tRC", "tRRD_S", "tRRD_L",
          "tFAW", "tCCD_S", "tCCD_L", "tWTR_S", "tWTR_L", "tRTW", "tRTP", "tWR", "tRFC", "tREFI",
          "tRFCpb", "tREFIpb"]
WIDE = {"tRFC", "tREFI", "tRFCpb", "tREFIpb"}   # 16-bit register fields; all others are 8-bit
TW_NARROW, TW_WIDE = 8, 16
STRUCT = ["dq", "bl", "bank_groups", "banks_per_group", "rows", "columns", "refpb"]
INIT = ["t_reset_wait", "n_mrs", "t_mrd", "t_zqinit"]
REF_POSTPONE_MAX = 8      # DDR4 allows up to 8 postponed REFs (spec 1.1)
AXI_DATA_BYTES = 8        # AXI data bus is 64 bits (plan decision P2)


class CfgError(Exception):
    pass


def is_pow2(n):
    return n > 0 and (n & (n - 1)) == 0


def load(fname):
    path = os.path.join(ROOT, "cfg", fname)
    with open(path, encoding="utf-8") as f:
        doc = yaml.safe_load(f)
    for key in ("name", "tck_ps", "structure", "timing", "init"):
        if key not in doc:
            raise CfgError(f"{fname}: missing '{key}'")
    for k in STRUCT:
        if k not in doc["structure"]:
            raise CfgError(f"{fname}: structure.{k} missing")
    for k in INIT:
        if k not in doc["init"]:
            raise CfgError(f"{fname}: init.{k} missing")
    extra = set(doc["timing"]) - set(TIMING)
    if extra:
        raise CfgError(f"{fname}: unknown timing parameters {sorted(extra)}")
    t = {}
    for k in TIMING:
        e = doc["timing"].get(k)
        if not isinstance(e, dict) or "value" not in e or "src" not in e:
            raise CfgError(f"{fname}: timing.{k} needs value and src")
        v = e["value"]
        if not isinstance(v, int) or v < 0:
            raise CfgError(f"{fname}: timing.{k} = {v!r} is not a non-negative integer")
        limit = (1 << (TW_WIDE if k in WIDE else TW_NARROW)) - 1
        if v > limit:
            raise CfgError(f"{fname}: timing.{k} = {v} does not fit its {limit.bit_length()}-bit register field")
        t[k] = v
    doc["_t"] = t
    return doc


def check(doc):
    """Rules between values. Errors stop generation; warnings are recorded in the outputs."""
    n, s, t = doc["name"], doc["structure"], doc["_t"]
    errors, warnings = [], []

    def need(cond, msg):
        if not cond:
            errors.append(f"{n}: {msg}")

    for k in ("dq", "bl", "bank_groups", "banks_per_group", "rows", "columns"):
        need(isinstance(s[k], int) and is_pow2(s[k]), f"structure.{k} = {s[k]} must be a power of two")
    need(isinstance(s["refpb"], bool), "structure.refpb must be true or false")
    if errors:
        return errors, warnings
    burst = s["bl"] // 2
    need(s["bl"] >= 2, "bl must be at least 2")
    need(s["columns"] % s["bl"] == 0, "columns must be a multiple of bl")
    need((s["dq"] * s["bl"] // 8) % AXI_DATA_BYTES == 0, "burst bytes must be a whole number of 64-bit AXI beats")
    for k in ("CL", "CWL", "tRCD_RD", "tRCD_WR", "tRP", "tRPab", "tRAS", "tRC", "tRRD_S", "tFAW",
              "tCCD_S", "tWTR_S", "tRTW", "tRTP", "tWR", "tRFC", "tREFI"):
        need(t[k] >= 1, f"{k} must be at least 1 clock")
    need(t["tRC"] >= t["tRAS"] + t["tRP"], f"tRC {t['tRC']} < tRAS + tRP = {t['tRAS'] + t['tRP']}")
    need(t["tCCD_S"] >= burst, f"tCCD_S {t['tCCD_S']} < burst length {burst} clocks (data bus overlap)")
    need(t["tCCD_L"] >= t["tCCD_S"], "tCCD_L < tCCD_S")
    need(t["tRRD_L"] >= t["tRRD_S"], "tRRD_L < tRRD_S")
    need(t["tWTR_L"] >= t["tWTR_S"], "tWTR_L < tWTR_S")
    need(t["tRPab"] >= t["tRP"], "tRPab < tRP")
    need(t["CL"] + burst <= t["tRTW"] + t["CWL"],
         f"tRTW {t['tRTW']} lets write data overlap read data (needs >= CL + burst - CWL = {t['CL'] + burst - t['CWL']})")
    need(t["tREFI"] > t["tRFC"], "tREFI must exceed tRFC")
    if s["bank_groups"] == 1:
        for a, b in (("tRRD_S", "tRRD_L"), ("tCCD_S", "tCCD_L"), ("tWTR_S", "tWTR_L")):
            need(t[a] == t[b], f"no bank groups, so {a} must equal {b}")
    if s["refpb"]:
        need(t["tRFCpb"] >= 1 and t["tREFIpb"] >= 1, "refpb needs tRFCpb and tREFIpb")
        need(t["tREFIpb"] * s["bank_groups"] * s["banks_per_group"] <= t["tREFI"],
             "tREFIpb x banks exceeds tREFI (per-bank refresh would fall behind)")
        need(t["tRFCpb"] < t["tRFC"], "tRFCpb must be shorter than tRFC")
    else:
        need(t["tRFCpb"] == 0 and t["tREFIpb"] == 0, "tRFCpb/tREFIpb must be 0 when refpb is false")
    # tRRD_S is a minimum between ANY two ACTs, so the 5th ACT is always >= 4 x tRRD_S after the 1st.
    if t["tFAW"] <= 4 * t["tRRD_S"]:
        warnings.append(f"{n}: tFAW {t['tFAW']} <= 4 x tRRD_S = {4 * t['tRRD_S']}: tRRD alone already spaces "
                        f"5 ACTs further apart than tFAW, so the tFAW window can never delay an ACT on this "
                        f"profile (its 'window full' coverage bin is unreachable here)")
    return errors, warnings


def derive(doc):
    s, t = doc["structure"], doc["_t"]
    banks = s["bank_groups"] * s["banks_per_group"]
    burst_bytes = s["dq"] * s["bl"] // 8
    d = {
        "burst_clk": s["bl"] // 2,
        "banks": banks,
        "burst_bytes": burst_bytes,
        "axi_beats": burst_bytes // AXI_DATA_BYTES,
        "offset_bits": int(math.log2(burst_bytes)),
        "col_bits": int(math.log2(s["columns"] // s["bl"])),      # burst-column address bits
        "bank_bits": int(math.log2(s["banks_per_group"])),
        "bg_bits": int(math.log2(s["bank_groups"])),
        "row_bits": int(math.log2(s["rows"])),
        "page_bytes": s["columns"] * s["dq"] // 8,
        "peak_gbps": round(s["dq"] * 2 / t_ns(doc) / 8, 3),       # GB/s: 2 transfers per clock
    }
    d["addr_bits"] = d["offset_bits"] + d["col_bits"] + d["bank_bits"] + d["bg_bits"] + d["row_bits"]
    return d


def t_ns(doc):
    return doc["tck_ps"] / 1000.0


def sv_block(doc, d, pid):
    s, t, i = doc["structure"], doc["_t"], doc["init"]
    L = []

    def p(name, val, comment=""):
        L.append(f"  localparam integer {name:<16} = {val};" + (f"  // {comment}" if comment else ""))

    p("PROFILE_ID", pid, doc["name"])
    p("TCK_PS", doc["tck_ps"])
    p("DQ", s["dq"], "channel data bits")
    p("BL", s["bl"], "burst length in beats")
    p("BURST_CLK", d["burst_clk"], "clocks per burst on the data bus")
    p("DATA_W", 2 * s["dq"], "DRAM-side data bits per clock (2 beats, DDR)")
    p("N_BG", s["bank_groups"], "1 = no bank groups")
    p("HAS_BG", int(s["bank_groups"] > 1))
    p("N_BANK_PER_BG", s["banks_per_group"])
    p("N_BANKS", d["banks"])
    p("ROW_BITS", d["row_bits"])
    p("BG_BITS", d["bg_bits"], "0 when there are no bank groups")
    p("BANK_BITS", d["bank_bits"], "bank within a group")
    p("COL_BITS", d["col_bits"], "burst-column address bits")
    p("OFFSET_BITS", d["offset_bits"], "byte offset within one burst")
    p("ADDR_BITS", d["addr_bits"], "physical address bits decoded")
    p("BURST_BYTES", d["burst_bytes"])
    # Stage 9 perf-only build (+define+MC_AXI_WIDE): the AXI data bus as wide as the DRAM moves per clock
    # (at least 64 bits), so the port is not the bottleneck when comparing with Ramulator. Default: P2.
    wide = d["burst_bytes"] // max(AXI_DATA_BYTES, d["burst_bytes"] // d["burst_clk"])
    L.append("`ifdef MC_AXI_WIDE")
    p("AXI_BEATS", wide, "AXI beats per DRAM burst, wide-port perf build")
    L.append("`else")
    p("AXI_BEATS", d["axi_beats"], "64-bit AXI beats per DRAM burst")
    L.append("`endif")
    p("REFPB_EN", int(s["refpb"]))
    for k in TIMING:
        p(f"{k.upper()}_DEF", t[k])
    for k in INIT:
        p(f"INIT_{k.upper()}", i[k])
    return L


def gen_sv(docs):
    L = ["// GENERATED by scripts/gen_cfg.py from cfg/*.yaml. Do not edit; edit the YAML and rerun.",
         "//",
         "// Plan decision P1: structure is fixed at compile time by the selected profile; the *_DEF timing",
         "// values are the reset values of the APB timing registers (all timing is in clocks).",
         "// Select a profile with +define+MC_PROFILE_LPDDR4 or +define+MC_PROFILE_HBM2 (default DDR4_2400).",
         "/* verilator lint_off UNUSEDPARAM */  // each module uses only some of these",
         "package mc_cfg_pkg;",
         f"  localparam integer REF_POSTPONE_MAX = {REF_POSTPONE_MAX};   // refresh debt limit",
]
    order = [docs[1], docs[2], docs[3], docs[0]]  # LPDDR4, HBM2, FORMAL, then DDR4 as the default branch
    for n, (doc, d, define, pid) in enumerate(order):
        if define:
            L.append(f"`{'ifdef' if n == 0 else 'elsif'} {define}")
        else:
            L.append("`else")
        L += sv_block(doc, d, pid)
        # timing field widths: the register map's 8 / 16 bits, except the formal profile's reduced counters
        tn, tw = (4, 6) if define == "MC_PROFILE_FORMAL" else (TW_NARROW, TW_WIDE)
        L += [f"  localparam integer TW_NARROW        = {tn};   // width of most timing register fields",
              f"  localparam integer TW_WIDE          = {tw};  // tRFC, tREFI, tRFCpb, tREFIpb"]
    L += ["`endif",
          f"  // AXI data bytes per beat: {AXI_DATA_BYTES} (P2); wider only in the MC_AXI_WIDE perf build.",
          "  localparam integer AXI_DATA_BYTES   = BURST_BYTES / AXI_BEATS;",
          "  // Helper: bank index from {bank group, bank}.",
          "  localparam integer BANK_IDX_BITS    = BG_BITS + BANK_BITS;",
          "  // Bank-group signal width: 1 when there are no bank groups (the field is then always 0).",
          "  localparam integer BG_W             = (BG_BITS > 0) ? BG_BITS : 1;",
          "",
          "  // Timing register bundle, one field per parameter in cfg order (docs/regmap.md).",
          "  typedef struct packed {"]
    for k in TIMING:
        L.append(f"    logic [{'TW_WIDE' if k in WIDE else 'TW_NARROW'}-1:0] {k.lower()};")
    L.append("  } timing_t;")
    L.append("  localparam timing_t TIMING_DEF = '{")
    L.append(",\n".join(f"    {k.lower()}: {'TW_WIDE' if k in WIDE else 'TW_NARROW'}'({k.upper()}_DEF)" for k in TIMING))
    L += ["  };", ""]
    # Register access by index (APB timing registers at TIMING_REG_BASE + 4 x index, docs/regmap.md).
    L += [f"  localparam integer N_TIMING         = {len(TIMING)};",
          "  localparam integer TIMING_REG_BASE  = 'h040;",
          "  function automatic logic [31:0] timing_get(input timing_t t, input int unsigned idx);",
          "    case (idx)"]
    L += [f"      {i}: return 32'(t.{k.lower()});" for i, k in enumerate(TIMING)]
    L += ["      default: return '0;", "    endcase", "  endfunction",
          "  /* verilator lint_off UNUSEDSIGNAL */  // a register write uses only the field's width",
          "  function automatic timing_t timing_set(input timing_t t, input int unsigned idx, input logic [31:0] v);",
          "    timing_t r;", "    r = t;", "    case (idx)"]
    L += [f"      {i}: r.{k.lower()} = v[{'TW_WIDE' if k in WIDE else 'TW_NARROW'}-1:0];" for i, k in enumerate(TIMING)]
    L += ["      default: ;", "    endcase", "    return r;", "  endfunction", "  /* verilator lint_on UNUSEDSIGNAL */",
          "endpackage", "/* verilator lint_on UNUSEDPARAM */", ""]
    return "\n".join(L)


def gen_json(doc, d, warnings):
    return json.dumps({
        "name": doc["name"], "tck_ps": doc["tck_ps"], "structure": doc["structure"],
        "derived": d, "timing": doc["_t"],
        "timing_src": {k: doc["timing"][k]["src"] for k in TIMING},
        "timing_alt_dramsim3": {k: doc["timing"][k]["alt"] for k in TIMING if "alt" in doc["timing"][k]},
        "init": doc["init"], "ref_postpone_max": REF_POSTPONE_MAX, "warnings": warnings,
    }, indent=2) + "\n"


def gen_table(docs, warns):
    names = [d[0]["name"] for d in docs]
    L = ["# Timing profiles", "",
         "GENERATED by `scripts/gen_cfg.py` from `cfg/*.yaml`. All values in clocks (tCK).",
         "A value in brackets is DRAMSim3's, where it differs (LPDDR4: DRAMSim3 has no 3200 config).",
         "Rule forms (which commands each parameter constrains) are in `docs/timing_rules.md`.", "",
         "| Parameter | " + " | ".join(names) + " |", "|---|" + "---|" * len(names)]
    L.append("| tCK (ps) | " + " | ".join(str(d[0]["tck_ps"]) for d in docs) + " |")
    for k in STRUCT:
        L.append(f"| {k} | " + " | ".join(str(d[0]["structure"][k]) for d in docs) + " |")
    for k in ("burst_clk", "burst_bytes", "page_bytes", "addr_bits", "peak_gbps"):
        L.append(f"| {k} (derived) | " + " | ".join(str(d[1][k]) for d in docs) + " |")
    for k in TIMING:
        cells = []
        for doc, _d in docs:
            e = doc["timing"][k]
            cells.append(f"{e['value']}" + (f" [{e['alt']}]" if "alt" in e else ""))
        L.append(f"| {k} | " + " | ".join(cells) + " |")
    L += ["", "## Sources per value", ""]
    for doc, _d in docs:
        L.append(f"### {doc['name']}")
        L.append("")
        for k in TIMING:
            L.append(f"- `{k}` = {doc['_t'][k]}: {doc['timing'][k]['src']}")
        L.append("")
    L += ["## Checker warnings", ""]
    L += [f"- {w}" for w in warns] or ["- none"]
    L.append("")
    return "\n".join(L)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--check", action="store_true")
    args = ap.parse_args()
    docs, all_err, all_warn = [], [], []
    for fname, define, pid in PROFILES:
        doc = load(fname)
        err, warn = check(doc)
        all_err += err
        all_warn += warn
        docs.append((doc, derive(doc) if not err else None, define, pid, warn))
    if all_err:
        for e in all_err:
            print("ERROR:", e, file=sys.stderr)
        sys.exit(1)
    outputs = {os.path.join("rtl", "mc_cfg_pkg.sv"): gen_sv([(a, b, c, e) for a, b, c, e, _ in docs]),
               os.path.join("docs", "timing_table.md"): gen_table([(a, b) for a, b, *_ in docs], all_warn)}
    for doc, d, _c, _p, warn in docs:
        outputs[os.path.join("cfg", "generated", doc["name"].lower() + ".json")] = gen_json(doc, d, warn)
    stale = []
    for rel, text in outputs.items():
        path = os.path.join(ROOT, rel)
        old = open(path, encoding="utf-8").read() if os.path.exists(path) else None
        if args.check:
            if old != text:
                stale.append(rel)
        elif old != text:
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "w", encoding="utf-8", newline="\n") as f:
                f.write(text)
            print("wrote", rel)
    for w in all_warn:
        print("WARNING:", w)
    if stale:
        print("STALE (rerun scripts/gen_cfg.py):", ", ".join(stale), file=sys.stderr)
        sys.exit(1)
    print(f"gen_cfg: {len(PROFILES)} profiles OK" + (" (outputs up to date)" if args.check else ""))


if __name__ == "__main__":
    main()
