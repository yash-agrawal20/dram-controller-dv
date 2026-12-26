"""mc_addr.py: Python mirror of rtl/addr_map.sv, shared by the Stage 9 scripts (host and Ramulator container).

decode(g, addr, xor) -> (bg, bank, row, col), the fields the controller puts on the DRAM bus.
Checked against the RTL by perf/analyse.py (the CAS commands the bench logs with CMD=1).
"""
import json
import pathlib

PROFILES = {"DDR4": "ddr4_2400", "LPDDR4": "lpddr4_3200", "HBM2": "hbm2"}


def geometry(profile, root=None):
    root = pathlib.Path(root) if root else pathlib.Path(__file__).resolve().parent.parent
    j = json.loads((root / "cfg" / "generated" / f"{PROFILES[profile]}.json").read_text())
    d = dict(j["derived"])
    d["name"] = j["name"]
    d["tck_ps"] = j["tck_ps"]
    d["timing"] = j["timing"]
    return d


def decode(g, addr, xor):
    a = addr >> g["offset_bits"]
    cb, bb, gb = g["col_bits"], g["bank_bits"], g["bg_bits"]
    ib = bb + gb                          # flat bank index bits, {bg, bank}
    nbanks = g["banks"]
    if not xor:
        col = a & ((1 << cb) - 1)
        bidx = (a >> cb) & (nbanks - 1)
        row = (a >> (cb + ib)) & ((1 << g["row_bits"]) - 1)
    else:
        braw = a & (nbanks - 1)           # bg lowest, then bank
        if gb:
            braw = ((braw & ((1 << gb) - 1)) << bb) | (braw >> gb)
        col = (a >> ib) & ((1 << cb) - 1)
        row = (a >> (ib + cb)) & ((1 << g["row_bits"]) - 1)
        bidx = (braw ^ row) & (nbanks - 1)
    return bidx >> bb, bidx & ((1 << bb) - 1), row, col
