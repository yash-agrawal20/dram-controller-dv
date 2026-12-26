#!/usr/bin/env python3
"""mutants.py: mutation testing of the mc_lite verification environment (Stage 7).

Usage (from the repo root, through the junction):
    python mutants/mutants.py gen                  # switchable work copy + one patch per mutant
    RTL_DIR=$WORK_ROOT/mutation/rtl BUILD_TAG=mut_DDR4   bash scripts/uvm_build.sh DDR4
    RTL_DIR=$WORK_ROOT/mutation/rtl BUILD_TAG=mut_LPDDR4 bash scripts/uvm_build.sh LPDDR4
    python mutants/mutants.py run [--only 3,7] [--jobs 3]
    python mutants/mutants.py report               # -> docs/mutation_report.md

Ported from the MooresLab bridge runner (same rules):
  * Every mutant is a small change to rtl/, listed in MUTANTS with the exact original text (which must occur
    once in its file) and the mutated text. mutants/patches/Mnn.patch is the plain diff of that change.
    A mutant may need more than one edit (for example the postponement limit appears twice); each edit is
    in the patch.
  * rtl/ is never modified. "gen" writes a work copy in which every edit is guarded by a run-time selector
    read from +MUT=<n>:  expression ((mut_sel == n) ? (mutated) : (original)), statement
    if (mut_sel == n) begin mutated end else begin original end. One build per profile serves every
    mutant, and +MUT=0 (the default) is the original design.
  * "run" executes the kill suite of the mutant's profile(s) for MUT=0 and every mutant, same seeds.
  * A mutant is KILLED by a run when the run differs from the MUT=0 run of the same test and seed in a way
    a checker reports: a different verdict, an error message (tag + text, numbers collapsed) that the
    baseline did not have, a different count for some error tag, or a hang.
  * Each kill is attributed to the checker kinds that reported it (KINDS below). "Killed by assertions" means
    the SVA checkers (Stage 5) reported it in some run; "assertions alone" means they did and so would
    have killed it with every other checker removed.
"""
import argparse
import concurrent.futures as cf
import difflib
import json
import os
import re
import shlex
import shutil
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
WORK = os.environ.get("WORK_ROOT", os.path.join(os.path.expanduser("~"), "dv-tools", "work-mc"))
MUT_RTL = os.path.join(WORK, "mutation", "rtl")
RESULTS = os.path.join(ROOT, "mutants", "results.json")
PATCHES = os.path.join(ROOT, "mutants", "patches")
REPORT = os.path.join(ROOT, "docs", "mutation_report.md")
BASH = os.environ.get("BASH_EXE", r"C:\Program Files\Git\bin\bash.exe")   # Git Bash, not WSL

TT, SC, BF, RF, AM = "timing_tracker.sv", "scheduler.sv", "bank_fsm.sv", "refresh.sv", "addr_map.sv"
RR, WD, AR, CO, FE = "rd_return.sv", "wr_data.sv", "apb_regs.sv", "mc_core.sv", "axi_fe.sv"
AG, IN = "age_matrix.sv", "init_seq.sv"
D, L = "DDR4", "LPDDR4"

# (id, category, what it models, profiles, [(file, kind, original, mutated[, context]), ...])
# kind: "expr" replaces an expression, "stmt" a statement inside a procedural block ("" deletes it).
# The original text must occur exactly once in its file, or once inside `context`, which must itself be unique.
MUTANTS = [
    # --- the spec 7 list ---
    (1, "timing", "tRCD off by one: RD allowed one cycle early (spec: > instead of >=)", [D],
     [(TT, "expr", "ln(CNT_W'(tim.trcd_rd))", "ln(CNT_W'(tim.trcd_rd) - CNT_W'(1))")]),
    (2, "timing", "tFAW as a fixed window: a counter started by the first ACT, all four slots freed together", [D],
     [(TT, "expr", "ln(CNT_W'(tim.tfaw))",
       "(((faw[0] | faw[1] | faw[2] | faw[3]) != 0) ? maxn(maxn(faw[0], faw[1]), maxn(faw[2], faw[3])) "
       ": ln(CNT_W'(tim.tfaw)))")]),
    (3, "timing", "tCCD_L treated as tCCD_S (bank group ignored for RD -> RD)", [D],
     [(TT, "expr", "CNT_W'(tim.tccd_l)", "CNT_W'(tim.tccd_s)", "n_g_rd[g]  = maxn(n_g_rd[g],  ln(CNT_W'(tim.tccd_l)));")]),
    (4, "timing", "tWTR missing: WR -> RD waits only for the write burst (both bank-group cases)", [D],
     [(TT, "expr", "CNT_W'(tim.twtr_l)", "CNT_W'(0)"), (TT, "expr", "CNT_W'(tim.twtr_s)", "CNT_W'(0)")]),
    (5, "refresh", "refresh may be postponed 9 times (limit 9 instead of 8)", [D],
     [(RF, "expr", "DEBT_W'(REF_POSTPONE_MAX)", "DEBT_W'(REF_POSTPONE_MAX + 1)", "2'b10: if (debt == DEBT_W'(REF_POSTPONE_MAX))"),
      (RF, "expr", "DEBT_W'(REF_POSTPONE_MAX)", "DEBT_W'(REF_POSTPONE_MAX + 1)", "assign urgent    = (debt == DEBT_W'(REF_POSTPONE_MAX))")]),
    (6, "scheduler", "starvation cap disabled (CTRL.STARVE_EN ignored)", [D],
     [(SC, "expr", "ctrl.starve_en", "1'b0", "ctrl.sched_mode && ctrl.starve_en && have_req")]),
    (7, "bank state", "auto-precharge issued but the bank left marked open", [D],
     [(BF, "expr", "(hit && cmd inside {CMD_PRE, CMD_RDA, CMD_WRA})", "(hit && cmd == CMD_PRE)")]),
    (8, "address map", "address mapper swaps the bank and bank-group bits (RoBaCo)", [D],
     [(AM, "stmt", "braw = RIDX_W'(a >> COL_BITS);",
       "braw = RIDX_W'(a >> COL_BITS); "
       "braw = RIDX_W'(((braw & RIDX_W'(N_BG - 1)) << BANK_BITS) | (braw >> BG_BITS));")]),
    (9, "AXI", "read data tagged with the wrong AXI ID", [D],
     [(RR, "expr", "push_id", "push_id ^ ID_W'(1)", "q_id[qw]   <= push_id;")]),
    (10, "write buffer", "RAW forwarding takes the oldest matching write instead of the youngest (stale data)", [D],
     [(SC, "expr", "older[QDEPTH + 32'(raw_src[r])][QDEPTH + w]", "older[QDEPTH + w][QDEPTH + 32'(raw_src[r])]")]),
    (11, "registers", "PSLVERR not raised for a timing-register / CTRL write while busy", [D],
     [(AR, "expr", "(idle_only && !idle)", "1'b0")]),
    # --- timing tracker ---
    (12, "timing", "tRAS one cycle short", [D],
     [(TT, "expr", "ln(CNT_W'(tim.tras))", "ln(CNT_W'(tim.tras) - CNT_W'(1))")]),
    (13, "timing", "tRFC halved", [D],
     [(TT, "expr", "lw(tim.trfc)", "lw(tim.trfc >> 1)")]),
    (14, "timing", "tRRD_L treated as tRRD_S", [D],
     [(TT, "expr", "ln(CNT_W'(tim.trrd_l))", "ln(CNT_W'(tim.trrd_s))")]),
    (15, "timing", "write recovery tWR missing from WR -> PRE", [D],
     [(TT, "expr", "CNT_W'(tim.twr)", "CNT_W'(0)")]),
    (16, "timing", "WRA -> ACT without the internal precharge tRP", [D],
     [(TT, "expr", "WW'(g_wr_pre) + WW'(tim.trp)", "WW'(g_wr_pre)")]),
    (17, "timing", "PREA followed by tRPpb instead of tRPab", [L],
     [(TT, "expr", "lw(WW'(tim.trpab))", "lw(WW'(tim.trp))")]),
    (18, "data path", "write data driven one cycle after CWL", [D],
     [(WD, "expr", "now + WAIT_W'(tim.cwl)", "now + WAIT_W'(tim.cwl) + WAIT_W'(1)")]),
    # --- refresh ---
    (19, "refresh", "debt not incremented when an interval passes (refresh owed is forgotten)", [D],
     [(RF, "stmt", "debt <= debt + 1'b1;", "", "else                                    debt <= debt + 1'b1;")]),
    (20, "refresh", "per-bank refresh never advances to the next bank (bank 0 refreshed every time)", [L],
     [(RF, "stmt", "pb_bank <= (pb_bank == RIDX_W'(N_BANKS - 1)) ? '0 : pb_bank + 1'b1;", "")]),
    (21, "refresh", "urgent refresh does not hold requests back", [D],
     [(SC, "expr", "(ref_urgent || ref_commit)", "ref_commit", "ref_blk[i] = ref_go && (ref_urgent || ref_commit)")]),
    (22, "refresh", "BUG-002 reinserted: an opportunistic refresh is dropped after its PREA", [L],
     [(SC, "expr", "ref_urgent || ref_commit", "ref_urgent", "ref_go   = init_done && (ref_urgent || ref_commit")]),
    # --- scheduler, queues, hazards ---
    (23, "hazard", "RAW hazard ignored: a read goes to DRAM ahead of an older write to its address", [D],
     [(SC, "expr", "!(raw_found[i] && !e_fwd[i])", "1'b1")]),
    (24, "ordering", "same-ID read order not enforced", [D],
     [(SC, "stmt", "id_blk[r] = 1'b1;", "id_blk[r] = 1'b0;")]),
    (25, "scheduler", "FR-FCFS without row-hit priority (plain oldest-ready)", [D],
     [(SC, "expr", "e_virt[i] || is_cas(e_cmd[i])", "1'b0", "prio[i] = e_virt[i] || is_cas(e_cmd[i]);")]),
    (26, "write buffer", "drain mode entered one write above the high watermark", [D],
     [(CO, "expr", "(wq_count >= pol.wm_hi)", "(wq_count > pol.wm_hi)")]),
    (27, "age", "a read and a write arriving together: the read is not marked older", [D],
     [(AG, "expr", "valid[k] || (enq_a && k == int'(idx_a))", "valid[k]")]),
    # --- front end, data, registers, init ---
    (28, "AXI", "RLAST one beat early", [D],
     [(FE, "expr", "(r_beat == r_len)", "(r_beat == r_len - 8'd1)")]),
    (29, "AXI", "write SLVERR answered OKAY", [D],
     [(FE, "expr", "b_err[b_r] ? RESP_SLVERR : RESP_OKAY", "RESP_OKAY")]),
    (30, "data path", "write byte mask ignored (every byte written)", [D],
     [(WD, "expr", "push_mask", "{BURST_BYTES{1'b1}}", "f_mask[wp] <= push_mask;")]),
    (31, "counters", "row-hit counter also counts row misses", [D],
     [(CO, "expr", "cas_v && !cas_miss && !cas_conf", "cas_v && !cas_conf", "ev.hit       = cas_v && !cas_miss && !cas_conf;")]),
    (32, "registers", "STARVE_CAP bit 15 not written", [D],
     [(AR, "expr", "pwdata[WAIT_W-1:0]", "{1'b0, pwdata[WAIT_W-2:0]}", "pol.starve_cap <= pwdata[WAIT_W-1:0];")]),
    (33, "init", "one mode-register write fewer in the power-up sequence", [D],
     [(IN, "expr", "8'(INIT_N_MRS - 1)", "8'(INIT_N_MRS - 2)")]),
]

# Kill suites: one run per entry (test, seed, args). Random runs are shortened to 600 requests.
SUITE = {
    D: [(t, 1, "") for t in [
        "mc_init_test", "mc_reg_test", "mc_reg_busy_test", "mc_single_test", "mc_row_hit_test",
        "mc_row_conflict_test", "mc_bg_interleave_test", "mc_tfaw_test", "mc_refresh_load_test",
        "mc_refresh_postpone_test", "mc_starve_test", "mc_write_drain_test", "mc_raw_test", "mc_err_test",
        "mc_backpressure_test"]] + [
        ("mc_refresh_postpone_test", 1, "+NOPOSTPONE"),
        ("mc_random_test", 1, "+N=600"),
        ("mc_random_test", 2, "+N=600 +CLOSED"),
        ("mc_random_test", 3, "+N=600 +XOR +ADAPT"),
        ("mc_random_test", 4, "+N=600 +FCFS"),
    ],
    L: [("mc_refresh_load_test", 1, "+REFPB"), ("mc_refresh_postpone_test", 1, "+REFPB"),
        ("mc_refresh_load_test", 1, ""), ("mc_row_conflict_test", 1, ""),
        ("mc_random_test", 1, "+N=600 +REFPB"), ("mc_random_test", 2, "+N=600")],
}
RUN_TIMEOUT_S = 900
# A run ends after QUIT errors: enough to see which checkers report a mutant, without waiting out every
# response timeout of a broken design (a wrong-ID mutant is reported at 13 us, then stalls for 4 ms).
QUIT = 30

# Checker kinds, by error tag.
def kind_of(tag, text):
    if tag == "SVA":
        return "SVA"
    if tag == "DRAM-MODEL":
        return "MODEL"
    if tag.startswith("SB-"):
        return "SB"
    if tag.startswith("REG-") or tag in ("RegModel", "TB-REG") or tag.startswith("uvm_reg"):
        return "REG"
    if tag.startswith("AXI-") or tag.startswith("APB-"):
        return "PROTO"
    if tag in ("CNT",):
        return "CNT"
    if tag in ("TB-QUIET", "TB-WAIT", "TB-RUNAWAY", "PH_TIMEOUT", "HANG", "SIM"):
        return "HANG"
    return "INTENT"

KIND_NAMES = {
    "SVA": "SVA checkers (Stage 5)", "MODEL": "DRAM model (Stage 3)", "SB": "scoreboard",
    "REG": "register checker / RAL", "PROTO": "AXI / APB monitors", "CNT": "counter check (end of test)",
    "INTENT": "test intent check", "HANG": "hang / timeout",
}


# ----------------------------------------------------------------------------- gen
def gen():
    if os.path.isdir(MUT_RTL):
        shutil.rmtree(MUT_RTL)
    os.makedirs(MUT_RTL)
    if os.path.isdir(PATCHES):
        shutil.rmtree(PATCHES)
    os.makedirs(PATCHES)
    srcs = {}
    for fn in os.listdir(os.path.join(ROOT, "rtl")):
        if fn.endswith(".sv"):
            srcs[fn] = open(os.path.join(ROOT, "rtl", fn), encoding="utf-8", newline="").read()

    def locate(mid, fn, o, ctx):
        src = srcs[fn]
        ctx = ctx or o
        if src.count(ctx) != 1 or ctx.count(o) != 1:
            sys.exit(f"M{mid:02d}: {ctx!r} occurs {src.count(ctx)} times in {fn} (or the edit is not inside it once)")
        return src.index(ctx) + ctx.index(o)

    edits = []          # (file, pos, mid, kind, original, mutated)
    for mid, _, _, _, ed in MUTANTS:
        for e in ed:
            fn, kind, o, n = e[:4]
            edits.append((fn, locate(mid, fn, o, e[4] if len(e) > 4 else ""), mid, kind, o, n))
    # patches: every edit of one mutant applied to the original files
    for mid, cat, what, _, _ in MUTANTS:
        out = [f"# M{mid:02d} [{cat}] {what}\n"]
        mine = [e for e in edits if e[2] == mid]
        for fn in sorted({e[0] for e in mine}):
            mut = srcs[fn]
            for _, pos, _, kind, o, n in sorted((e for e in mine if e[0] == fn), key=lambda e: -e[1]):
                mut = mut[:pos] + (n if n else "/* deleted */") + mut[pos + len(o):]
            out += difflib.unified_diff(srcs[fn].splitlines(True), mut.splitlines(True), f"a/rtl/{fn}", f"b/rtl/{fn}", n=2)
        with open(os.path.join(PATCHES, f"M{mid:02d}.patch"), "w", encoding="utf-8", newline="\n") as fh:
            fh.writelines(out)
    # switchable work copy: guards applied right to left so positions stay valid
    for fn, src in srcs.items():
        mine = sorted((e for e in edits if e[0] == fn), key=lambda e: -e[1])
        for i in range(len(mine) - 1):
            if mine[i + 1][1] + len(mine[i + 1][4]) > mine[i][1]:
                sys.exit(f"{fn}: edits of M{mine[i + 1][2]:02d} and M{mine[i][2]:02d} overlap")
        work = src
        for _, pos, mid, kind, o, n in mine:
            if kind == "expr":
                rep = f"((mut_sel == {mid}) ? ({n}) : ({o}))"
            else:
                rep = f"if (mut_sel == {mid}) begin {n} end else begin {o} end"
            work = work[:pos] + rep + work[pos + len(o):]
        if mine:
            m = re.search(r"^\);[ \t]*$", work, re.M)
            work = (work[:m.end()] + "\n  int mut_sel = 0;   // mutation selector (+MUT=<n>), work copy only\n"
                    "  initial void'($value$plusargs(\"MUT=%d\", mut_sel));" + work[m.end():])
        with open(os.path.join(MUT_RTL, fn), "w", encoding="utf-8", newline="\n") as fh:
            fh.write(work)
    shutil.copy(os.path.join(ROOT, "rtl", "rtl.f"), MUT_RTL)
    print(f"gen: {len(MUTANTS)} mutants; work copy in {MUT_RTL}; patches in mutants/patches/")


# ----------------------------------------------------------------------------- run
def norm(msg):
    return re.sub(r"0x[0-9a-fA-F_]+|\d+", "#", msg).strip()


def parse_log(path, rc, timed_out):
    txt = open(path, encoding="utf-8", errors="replace").read().replace("\r", "") if os.path.exists(path) else ""
    msgs, counts = set(), {}
    for line in txt.splitlines():
        m = re.match(r"(UVM_ERROR|UVM_FATAL) (\S+)\(\d+\) @ \d+: \S+ \[([^\]]+)\] (.*)", line)
        if m:
            msgs.add((m.group(3), norm(m.group(4))))
        elif re.match(r"(\[\d+\] )?%Error", line) and "Verilog $stop" not in line:
            msgs.add(("SIM", norm(line)))
    m = re.search(r"\*\* Report counts by id(.*)", txt, re.S)
    if m:
        for tag, n in re.findall(r"^\[([^\]]+)\]\s+(\d+)", m.group(1), re.M):
            counts[tag] = int(n)
    if timed_out or rc == 124:
        verdict = "HANG"
    else:
        verdict = "PASS" if ("MC_TB_RESULT: PASS" in txt and rc == 0
                             and re.search(r"^UVM_ERROR :\s+0$", txt, re.M)) else "FAIL"
    return {"verdict": verdict, "msgs": sorted(list(k) for k in msgs), "counts": counts}


def run_one(prof, mid, test, seed, args):
    env = dict(os.environ, BUILD_TAG=f"mut_{prof}", RUN_TIMEOUT=str(RUN_TIMEOUT_S))
    cmd = ["scripts/uvm_run.sh", prof, test, str(seed)] + args.split() + [f"+MUT={mid}", f"+MAX_ERRORS={QUIT}"]
    timed_out, rc, out = False, 0, ""
    try:
        p = subprocess.run([BASH, "-c", " ".join(shlex.quote(c) for c in cmd)], cwd=ROOT, env=env,
                           capture_output=True, text=True, encoding="utf-8", errors="replace",
                           timeout=RUN_TIMEOUT_S + 120)
        rc, out = p.returncode, p.stdout
    except subprocess.TimeoutExpired:
        timed_out = True
    m = re.search(r"\((/[^)]*\.log)\)", out)
    suf = "".join("_" + re.sub(r"[^A-Za-z0-9]", "-", a.lstrip("+"))
                  for a in args.split() + [f"+MUT={mid}", f"+MAX_ERRORS={QUIT}"])
    log = os.path.join(WORK, f"uvm_mut_{prof}", "logs", f"{test}{suf}_s{seed}.log")
    if m:
        log = m.group(1)
        if log.startswith("/c/"):
            log = "C:/" + log[3:]
    # uvm_run.sh exits 1 on any failure; the timeout inside it gives 124 in the log's exit (reported as exit=124)
    hang = timed_out or "exit=124" in out
    r = parse_log(log, 0 if "PASS " in out[:6] else 1, hang)
    for ext in (".dat", ".csv"):
        try:
            os.remove(log[:-4] + ext)
        except OSError:
            pass
    return r


def key(prof, test, seed, args):
    return f"{prof} {test} s{seed} {args}".strip()


def run(only, jobs):
    results = json.load(open(RESULTS)) if os.path.exists(RESULTS) and only else {}
    sel = [m for m in MUTANTS if not only or m[0] in {int(x) for x in only.split(",")}]
    profs = sorted({p for m in sel for p in m[3]})
    work = [(p, 0, t, s, a) for p in profs for (t, s, a) in SUITE[p]]
    work += [(p, m[0], t, s, a) for m in sel for p in m[3] for (t, s, a) in SUITE[p]]
    with cf.ThreadPoolExecutor(max_workers=jobs) as ex:
        futs = {ex.submit(run_one, *w): w for w in work}
        for n, f in enumerate(cf.as_completed(futs), 1):
            p, mid, t, s, a = futs[f]
            results.setdefault(str(mid), {})[key(p, t, s, a)] = f.result()
            if n % 25 == 0 or n == len(work):
                print(f"  {n}/{len(work)} runs", flush=True)
    with open(RESULTS, "w", encoding="utf-8", newline="\n") as fh:
        json.dump(results, fh, indent=0, sort_keys=True)
    bad = [k for k, v in results.get("0", {}).items() if v["verdict"] != "PASS"]
    print(f"run: {len(work)} runs; baseline not passing: {bad or 'none'}")


# ----------------------------------------------------------------------------- report
def diff_run(base, mut):
    reasons, kinds = [], set()
    if mut["verdict"] != base["verdict"]:
        reasons.append(f"verdict {base['verdict']} -> {mut['verdict']}")
        if mut["verdict"] == "HANG":
            kinds.add("HANG")
    bset = {tuple(x) for x in base["msgs"]}
    for tag, msg in sorted({tuple(x) for x in mut["msgs"]} - bset):
        reasons.append(f"[{tag}] {msg[:100]}")
        kinds.add(kind_of(tag, msg))
    for t in sorted(set(base["counts"]) | set(mut["counts"])):
        if t.startswith("UVM") or t in ("RNTST", "UVM/RELNOTES"):
            continue
        b, m = base["counts"].get(t, 0), mut["counts"].get(t, 0)
        if b != m and not any(r.startswith(f"[{t}]") for r in reasons) and (b or m) and t.isupper():
            if any(tuple(x)[0] == t for x in mut["msgs"]):
                reasons.append(f"[{t}] count {b} -> {m}")
                kinds.add(kind_of(t, ""))
    return bool(reasons), reasons, kinds


# Mutants that no test can kill, with the reason (filled in after the run, each one argued).
EQUIVALENT = {}

# What the first full run (2026-12-25, Stage 5/6 checkers) left alive, and what was added to kill it.
FIRST_RUN = [
    ("M20", "per-bank refresh stuck on bank 0",
     "Every REFpb still paid the refresh debt, so C01 held; nothing checked that each bank is refreshed. "
     "Added **C07**: in per-bank mode every bank is refreshed within N_BANKS + 10 tREFIpb (round robin with a "
     "debt of at most 8 needs N_BANKS + 8). A real retention bug: banks 1-7 would lose data."),
    ("M21", "urgent refresh does not hold requests back",
     "Refresh commands still win the bus when ready, so the refresh is only delayed (row hits and ACTs slip in "
     "while the PREA waits for tRAS / tWR), never lost: C01 held. Added **C06**: while the refresh is urgent, "
     "no ACT, RD or WR for a request."),
    ("M25", "FR-FCFS without row-hit priority",
     "A PRE is never a candidate while its own bank has a row hit waiting (`hit_pending`), so the mutant only "
     "changes which of two banks gets the bus first: no data, protocol or timing error, and performance moves "
     "both ways (DDR4 random s3, XOR + adaptive: mean read latency 519 -> 134 cycles with the mutant, because "
     "oldest-first keeps the oldest request below the starvation cap; s1: within 1%). A performance threshold "
     "would not be robust, so added **C08** (white-box): outside head-of-line mode no ACT or PRE for a request "
     "while a row-hit CAS is a candidate. The s3 measurement goes to the Stage 9 cap study (D14)."),
    ("M27", "same-cycle read and write: the read not marked older",
     "Invisible at the AXI ports: the pair is left unordered, and AXI orders no read against a write, so either "
     "result is legal and the scoreboard accepts both. The checkers took age from the wait counters, never "
     "from the age matrix. Added **C09** (white-box): the age matrix agrees with the wait counters (equal "
     "waits: the read is older, D4)."),
]


def report():
    res = json.load(open(RESULTS))
    base = res["0"]
    rows, killed, equiv, surv, sva_any, sva_alone = [], 0, 0, [], 0, 0
    by_kind = {}
    for mid, cat, what, profs, _ in MUTANTS:
        r = res.get(str(mid), {})
        kill_tests, kinds, first = [], set(), ""
        for k in sorted(r):
            hit, reasons, kk = diff_run(base[k], r[k])
            if hit:
                kill_tests.append(k)
                kinds |= kk
                if not first:
                    first = f"{k}: {reasons[0]}"
        if kill_tests:
            status = "killed"
            killed += 1
            if "SVA" in kinds:
                sva_any += 1
        elif mid in EQUIVALENT:
            status = "equivalent"
            equiv += 1
        else:
            status = "**SURVIVED**"
            surv.append(mid)
        for k in kinds:
            by_kind[k] = by_kind.get(k, 0) + 1
        ev = (first or EQUIVALENT.get(mid, "-")).replace("|", "/")
        rows.append(f"| [M{mid:02d}](../mutants/patches/M{mid:02d}.patch) | {cat} | {what} | {'/'.join(profs)} | "
                    f"{status} | {', '.join(sorted(kinds)) or '-'} | {len(kill_tests)}/{len(r)} | {ev} |")
    nonequiv = len(MUTANTS) - equiv
    sim_only = killed - sva_any
    lines = [
        "# Mutation report (Stage 7)", "",
        "Generated by `mutants/mutants.py report` from `mutants/results.json`. Do not edit by hand.", "",
        f"{len(MUTANTS)} mutants of `rtl/` (diffs in [mutants/patches/](../mutants/patches/)). One UVM build per "
        "profile carries every mutant behind a run-time selector (`+MUT=<n>`; 0 is the original design). Each "
        "mutant runs the kill suite of its profile(s); a run kills it when its result differs from the unmutated "
        "run of the same test and seed: verdict, a new error message, a changed error count, or a hang.", "",
        "Kill suites: DDR4 " + str(len(SUITE[D])) + " runs (every directed test once, the postponement test with "
        "postponing off, four 600-request random runs: open page, closed page, XOR mapping + adaptive page, FCFS); "
        "LPDDR4 " + str(len(SUITE[L])) + " runs (per-bank refresh, the ping-pong test, random). A mutant runs on "
        "LPDDR4 when it needs per-bank refresh or a profile where tRPab differs from tRP.", "",
        f"Baseline (MUT=0): {len(base)} runs, {sum(v['verdict'] == 'PASS' for v in base.values())} PASS.", "",
        f"**Killed {killed} of {nonequiv} non-equivalent mutants**; {equiv} equivalent; survivors: "
        f"{', '.join(f'M{s:02d}' for s in surv) or 'none'}.", "",
        f"- Killed with the SVA checkers among the killers (killed by assertions alone): {sva_any}",
        f"- Killed only by simulation checkers (scoreboard, DRAM model, monitors, test checks): {sim_only}", "",
        "Killer kinds (a mutant can count for several): "
        + ", ".join(f"{KIND_NAMES[k]} {v}" for k, v in sorted(by_kind.items(), key=lambda x: -x[1])) + ".", "",
        "| Mutant | Category | Change | Profile | Status | Killed by | Killing runs | First evidence |",
        "|---|---|---|---|---|---|---|---|"] + rows + [
        "", "## Survivors of the first run", "",
        "The first full run (same suites, the Stage 5 checkers) killed 29 of 33. Each survivor was a checking "
        "gap, not an equivalent mutant; the rule added for it is in [timing_rules.md](timing_rules.md) and "
        "`tb/sva/mc_ctrl_checker.sv`, and the table above is the rerun with those rules.", "",
        "| Mutant | Change | Why it survived, and the fix |", "|---|---|---|"] + [
        f"| {m} | {w} | {why} |" for m, w, why in FIRST_RUN] + [
        "", "C08 and C09 are white-box: they read the scheduler's candidate set and the age matrix, so they check "
        "the controller against its own documented policy (FR-FCFS, D4), not against the DRAM or AXI. C06 and C07 "
        "are black-box: they keep their own refresh count from the command stream.", ""]
    with open(REPORT, "w", encoding="utf-8", newline="\n") as fh:
        fh.write("\n".join(lines))
    print(f"report: killed {killed}/{nonequiv}, by SVA {sva_any}, equivalent {equiv}, survivors {surv}")
    return 0 if not surv else 1


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("cmd", choices=["gen", "run", "report"])
    ap.add_argument("--only", default="", help="run: comma-separated mutant ids (the baseline always runs)")
    ap.add_argument("--jobs", type=int, default=3)
    o = ap.parse_args()
    if o.cmd == "gen":
        gen()
    elif o.cmd == "run":
        run(o.only, o.jobs)
    else:
        sys.exit(report())


if __name__ == "__main__":
    main()
