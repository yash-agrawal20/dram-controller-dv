#!/usr/bin/env python3
"""gen_traces.py: Stage 9 request traces, one file per (profile, pattern).

Each line is "R|W <hex byte address> <AXI ID>", one request = one DRAM burst (P2), the address aligned to
the burst. IDs are random over 16 (P5). Addresses are in the profile's own physical space
(cfg/generated/<profile>.json, derived.addr_bits), so one trace drives both address mappings:
the mapping decides which bank and row an address lands in, which is what the study measures.

Patterns (N requests each, fixed seed):
  seq     reads, one sequential stream of bursts from a random start
  rand    reads, uniform random bursts over the whole space
  stride  reads, stride = one page x number of banks: under RoBaCo every request is a new row of the
          same bank (worst case); BG-XOR spreads it over the banks
  mix     70 % reads / 30 % writes, four sequential streams picked at random per request
  hot     reads, 90 % to 8 hot rows (random column), 10 % uniform random
Variants for the cross-check (same requests, other IDs): rand_rr (IDs round-robin), mix_stream (one ID per
stream).

Usage: perf/gen_traces.py [--n N] [--out perf/traces]
"""
import argparse
import json
import pathlib
import random

ROOT = pathlib.Path(__file__).resolve().parent.parent
PROFILES = {"DDR4": "ddr4_2400", "LPDDR4": "lpddr4_3200", "HBM2": "hbm2"}
PATTERNS = ["seq", "rand", "stride", "mix", "hot"]


def geometry(profile):
    j = json.loads((ROOT / "cfg" / "generated" / f"{PROFILES[profile]}.json").read_text())
    d = j["derived"]
    return {
        "burst": d["burst_bytes"],
        "page": d["page_bytes"],
        "banks": d["banks"],
        "bursts": 1 << (d["addr_bits"] - d["offset_bits"]),   # burst addresses in the space
    }


def gen(profile, pattern, n, seed):
    g = geometry(profile)
    rng = random.Random(f"{profile}-{pattern}-{seed}")
    nb = g["bursts"]
    per_page = g["page"] // g["burst"]
    reqs = []

    def add(op, burst_idx):
        reqs.append((op, (burst_idx % nb) * g["burst"], rng.randrange(16)))

    if pattern == "seq":
        b0 = rng.randrange(nb)
        for i in range(n):
            add("R", b0 + i)
    elif pattern == "rand":
        for _ in range(n):
            add("R", rng.randrange(nb))
    elif pattern == "stride":
        b0 = rng.randrange(nb)
        step = per_page * g["banks"]
        for i in range(n):
            add("R", b0 + i * step)
    elif pattern == "mix":
        ptr = [rng.randrange(nb) for _ in range(4)]
        for _ in range(n):
            s = rng.randrange(4)
            add("R" if rng.random() < 0.7 else "W", ptr[s])
            ptr[s] += 1
    elif pattern == "hot":
        rows = [rng.randrange(nb // per_page) for _ in range(8)]
        for _ in range(n):
            if rng.random() < 0.9:
                add("R", rng.choice(rows) * per_page + rng.randrange(per_page))
            else:
                add("R", rng.randrange(nb))
    else:
        raise ValueError(pattern)
    return reqs


def variants(profile, reqs_rand, reqs_mix):
    """ID-assignment variants for the cross-check (same addresses and operations, other AXI IDs)."""
    g = geometry(profile)
    out = {"rand_rr": [(op, a, i % 16) for i, (op, a, _) in enumerate(reqs_rand)]}
    # mix with one ID per stream: a request continues the stream whose next burst it is
    nxt, ptr, mix = 0, {}, []
    for op, a, _ in reqs_mix:
        b = a // g["burst"]
        s = next((k for k, v in ptr.items() if v == b), None)
        if s is None:
            s, nxt = nxt, nxt + 1
        ptr[s] = b + 1
        mix.append((op, a, s % 16))
    out["mix_stream"] = mix
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--n", type=int, default=20000)
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--out", default=str(ROOT / "perf" / "traces"))
    a = ap.parse_args()
    out = pathlib.Path(a.out)
    out.mkdir(parents=True, exist_ok=True)
    n = 0
    for prof in PROFILES:
        made = {pat: gen(prof, pat, a.n, a.seed) for pat in PATTERNS}
        made.update(variants(prof, made["rand"], made["mix"]))
        for pat, reqs in made.items():
            with open(out / f"{prof}_{pat}.trace", "w", newline="\n") as f:
                for op, addr, rid in reqs:
                    f.write(f"{op} {addr:x} {rid}\n")
            n += 1
    print(f"gen_traces: {n} traces of {a.n} requests in {out}")


if __name__ == "__main__":
    main()
