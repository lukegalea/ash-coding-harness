#!/usr/bin/env python3
"""look_census.py — the observation-door replay census (,
). READ-ONLY and stdlib-only: no model call, no fire; it reads a
journal dump and prints tables.

    scripts/look-census.sh dump > /tmp/journal.jsonl   # on the gate host
    python3 scripts/look_census.py /tmp/journal.jsonl

Input: one JSON object per line {run_key, agent_key, status, step_count,
budget_spent, seq, tool, args, result, exit_code, duration_ms, recorded_at}
(args/result are the journal's JSON strings; the journal keeps the FULL
result, the model saw it capped at 32,000 chars — tokens here are the
model-visible chars / 4).

Views (the observation calls are read + grep + glob):
  named  the sibling census's closed run-key windows (create-census.sh): ds95
         intent arm, ds100 wall arm, ds106 clauses + wall, ds115/ds121 catalog
  draws  every arm of those draws (the baseline arms too): ds95..ds121
  post   every journaled call on/after 2026-12-10

Steps: the journal has no step id and recorded_at has 1 s resolution; calls
issued in one model step land within the same second (tools take ms), and a
model turn takes seconds, so a step boundary = a different recorded second.
This reproduces the runs' step_count to within 5% (3,412 clusters vs 3,572
steps over the draws view, the surplus being tool-less steps).

Questions (assignment LOOK): (1) exact redundancy; (2) chains; (3) symbol-
targeted reads; (4) range vs whole-file and the not-used share; (5) what the
kit can already resolve. The verdict applies the pre-stated threshold: a
router must plausibly cover >= 30% of the observation calls AND address a
measurable cost (tokens, calls, wall).
"""
import collections
import json
import random
import re
import statistics
import sys
from datetime import datetime

THRESHOLD = 0.30
CAP = 32000  # the model-visible result cap (Harness.ToolCall.Actions)
OBS = ("read", "grep", "glob")
EDITS = ("apply_edit", "edit", "edit_symbol", "edit_section", "edit_json", "write", "rewrite", "ash_edit")

NAMED = [
    ("ds95", "coder-bench-intent", 1796944002, 1796946088),
    ("ds100", "coder-bench-wall", 1796949240, 1796951140),
    ("ds106c", "coder-bench-clauses", 1797009413, 1797014676),
    ("ds106w", "coder-bench-wall", 1797010000, 1797013000),
    ("ds115", "coder-bench-catalog", 1797026042, 1797027314),
    ("ds121", "coder-bench-catalog", 1797046084, 1797047767),
]
DRAWS = [
    ("ds95", "coder-bench-wall", 1796941103, 1796943536),
    ("ds95", "coder-bench-intent", 1796944002, 1796946088),
    ("ds100", "coder-bench-wall", 1796949240, 1796951140),
    ("ds100", "coder-bench-zoo", 1796951424, 1796953579),
    ("ds106", "coder-bench-clauses", 1797009413, 1797014676),
    ("ds106", "coder-bench-wall", 1797008411, 1797012834),
    ("ds115", "coder-bench-wall", 1797023960, 1797025830),
    ("ds115", "coder-bench-catalog", 1797026042, 1797027314),
    ("ds121", "coder-bench-wall", 1797044083, 1797045930),
    ("ds121", "coder-bench-catalog", 1797046084, 1797047767),
]


def ts(r):
    return datetime.fromisoformat(r["recorded_at"]).timestamp()


def load(path):
    runs = collections.OrderedDict()
    for line in open(path):
        if not line.startswith("{"):
            continue
        r = json.loads(line)
        r["a"] = json.loads(r["args"]) if r["args"] else {}
        try:
            r["res"] = json.loads(r["result"]) if r["result"] else {}
        except Exception:
            r["res"] = {"_raw": r["result"]}
        r["n"] = int(re.search(r"-(\d+)$", r["run_key"]).group(1))
        r["tok"] = min(len(r["result"] or ""), CAP + 120) / 4
        runs.setdefault(r["run_key"], []).append(r)
    for v in runs.values():
        s = 0
        for j, r in enumerate(v):
            if j and ts(r) - ts(v[j - 1]) >= 1:
                s += 1
            r["step"] = s
            r["i"] = j
        for r in v:
            r["rem"] = s - r["step"]  # later steps that carry this result
    return runs


def in_windows(v, windows):
    r = v[0]
    return any(r["agent_key"] == k and lo <= r["n"] <= hi for _, k, lo, hi in windows)


def ok(r):
    return r["res"].get("ok") is True


def rr(r):
    x = r["res"].get("result")
    return x if isinstance(x, dict) else {}


def pct(a, b):
    return f"{a / b * 100:5.1f}%" if b else "  n/a"


def norm(a):
    return json.dumps({k: v for k, v in a.items() if v not in (None, False)}, sort_keys=True)


def files_of(r):
    res = rr(r)
    if r["tool"] == "glob":
        return list(res.get("files") or [])
    if r["tool"] == "grep":
        return [f["path"] for f in (res.get("files") or []) if isinstance(f, dict) and "path" in f]
    return []


# --------------------------------------------------------------------------
# Q1 exact redundancy
# --------------------------------------------------------------------------
def q1(runs):
    reads = collections.Counter()
    rtok = collections.Counter()
    rcarry = collections.Counter()
    ex = collections.defaultdict(list)
    exact_calls = set()
    overlap_calls = {}
    redundant_overlap_tok = 0.0
    q = collections.Counter()
    qtok = collections.Counter()
    for v in runs:
        seen = {}  # path -> [(digest, s, e)]
        edited = set()
        seen_q = {}
        for r in v:
            t = r["tool"]
            if t in EDITS and ok(r):
                p = rr(r).get("path") or r["a"].get("path")
                if p:
                    edited.add(p)
            if t == "read":
                if not ok(r):
                    c = "error"
                else:
                    res = rr(r)
                    p, d, s, e = res.get("path"), res.get("digest"), res.get("start_line"), res.get("end_line")
                    prev = seen.get(p, [])
                    if not prev:
                        c = "first (after own edit)" if p in edited else "first"
                    else:
                        same = [x for x in prev if x[0] == d]
                        if not same:
                            c = "changed (own edit)" if p in edited else "changed (external)"
                        else:
                            cov = set()
                            for _, a, b in same:
                                cov.update(range(a, b + 1))
                            want = set(range(s, e + 1))
                            if want <= cov:
                                c = "same digest, fully covered"
                                exact_calls.add((r["run_key"], r["i"]))
                            elif want & cov:
                                c = "same digest, partial overlap"
                                frac = len(want & cov) / len(want)
                                overlap_calls[(r["run_key"], r["i"])] = frac
                                redundant_overlap_tok += r["tok"] * frac
                            else:
                                c = "same digest, new lines (paging)"
                    seen.setdefault(p, []).append((d, s, e))
                    edited.discard(p)
                reads[c] += 1
                rtok[c] += r["tok"]
                rcarry[c] += r["tok"] * (1 + r["rem"])
                ex[c].append(r)
            elif t in ("grep", "glob") and ok(r):
                k = (t, norm(r["a"]))
                if k in seen_q:
                    same = seen_q[k] == r["result"]
                    c = f"{t} identical args" + (", identical result" if same else ", result changed")
                    q[c] += 1
                    qtok[c] += r["tok"]
                    ex[c].append(r)
                    if same:
                        exact_calls.add((r["run_key"], r["i"]))
                seen_q[k] = r["result"]
    return dict(reads=reads, rtok=rtok, rcarry=rcarry, ex=ex, q=q, qtok=qtok, exact=exact_calls,
                overlap=overlap_calls, overlap_tok=redundant_overlap_tok)


# --------------------------------------------------------------------------
# Q2 chains
# --------------------------------------------------------------------------
def q2(runs):
    heads = collections.Counter()
    tails = {}  # (run_key,i) -> (head, n_files, tool)
    ex = collections.defaultdict(list)
    ranged_hit = set()
    dead_retry = set()  # empty grep/glob, then within 1-2 steps a same-tool call that found something
    for v in runs:
        for j, r in enumerate(v):
            if r["tool"] not in ("grep", "glob") or not ok(r):
                continue
            fs = set(files_of(r))
            heads[r["tool"] + "_ok"] += 1
            if not fs:
                heads[r["tool"] + "_empty"] += 1
                for qx in v[j + 1:]:
                    if qx["step"] - r["step"] > 2:
                        break
                    if qx["step"] != r["step"] and qx["tool"] == r["tool"] and ok(qx) and files_of(qx):
                        dead_retry.add((r["run_key"], r["i"]))
                        break
            for qx in v[j + 1:]:
                if qx["step"] - r["step"] > 2:
                    break
                if qx["step"] == r["step"]:
                    continue
                if qx["tool"] == "read" and ok(qx) and rr(qx).get("path") in fs:
                    key = (qx["run_key"], qx["i"])
                    tails.setdefault(key, (r, len(fs), r["tool"]))
                    heads[r["tool"] + "_chain"] += 1
                    heads[r["tool"] + ("_chain_unique" if len(fs) == 1 else "_chain_multi")] += 1
                    ex[r["tool"]].append((r, qx, len(fs)))
                    # does the read window contain one of the grep's hit lines?
                    if r["tool"] == "grep":
                        res = rr(qx)
                        s, e = res.get("start_line"), res.get("end_line")
                        for f in rr(r).get("files") or []:
                            if f.get("path") == res.get("path") and any(s <= m["line"] <= e for m in f["matches"]):
                                ranged_hit.add(key)
                    break
    return dict(heads=heads, tails=tails, ex=ex, ranged_hit=ranged_hit, dead_retry=dead_retry)


# --------------------------------------------------------------------------
# Q3 symbol / definition-targeted reads
# --------------------------------------------------------------------------
FN = re.compile(r"^( *)(defp?|defmacrop?)\s")


def content_lines(res):
    out = {}
    for ln in (res.get("content") or "").split("\n"):
        m = re.match(r"\s*(\d+)│(.*)$", ln)
        if m:
            out[int(m.group(1))] = m.group(2)
    return out


def fn_unit(lines, L):
    """(start, end) of the def/defp whose block encloses line L, from the read's own text."""
    for s in range(L, min(lines) - 1, -1):
        m = FN.match(lines.get(s, ""))
        if not m:
            continue
        k = len(m.group(1))
        # one-liner: def foo, do: ...
        if re.search(r",\s*do:", lines[s]) and not lines[s].rstrip().endswith("do"):
            e = s
        else:
            e = None
            for x in range(s + 1, max(lines) + 1):
                if x not in lines:
                    break
                if re.match(r"^ {%d}end\b" % k, lines[x]):
                    e = x
                    break
        if e is not None and s <= L <= e:
            return s, e
        if e is not None and e < L:
            return None  # L sits between definitions
    return None


def edit_line(lines, a):
    """The line an apply_edit lands on, found in the read's text."""
    if a.get("old_text"):
        text = "\n".join(lines[k] for k in sorted(lines))
        first = a["old_text"].split("\n")[0].strip()
        if not first:
            return None
        for k in sorted(lines):
            if lines[k].strip() == first or first in lines[k]:
                return k
    if a.get("symbol"):
        name = re.split(r"[./]", a["symbol"].split("/")[0].split("@")[0])[-1] if "/" in a["symbol"] else None
        sym = a["symbol"]
        m = re.match(r"^(?:[A-Z][\w]*\.)*([a-z_]\w*[?!]?)/(\d+)$", sym)
        if m:
            for k in sorted(lines):
                if re.match(r"^\s*defp?\s+%s\b" % re.escape(m.group(1)), lines[k]):
                    return k
    return None


def q3(runs):
    out = collections.Counter()
    tok = collections.Counter()
    saved = 0.0
    saved_calls = set()
    sym_reads = set()
    ex = collections.defaultdict(list)
    for v in runs:
        for j, r in enumerate(v):
            if r["tool"] != "read" or not ok(r):
                continue
            res = rr(r)
            p, s, e = res.get("path"), res.get("start_line") or 1, res.get("end_line") or 0
            nxt = None
            for q in v[j + 1:]:
                if q["tool"] == "read" and ok(q) and rr(q).get("path") == p:
                    break
                if q["tool"] in EDITS and ok(q) and (rr(q).get("path") or q["a"].get("path")) == p:
                    nxt = q
                    break
            if nxt is None:
                cls = "no edit of this file follows"
            else:
                a = nxt["a"]
                if nxt["tool"] == "apply_edit" and a.get("symbol"):
                    cls = "next edit: symbol selector"
                    sym_reads.add((r["run_key"], r["i"]))
                elif nxt["tool"] == "apply_edit" and a.get("old_text"):
                    cls = "next edit: old_text"
                elif nxt["tool"] == "write":
                    cls = "next edit: write"
                else:
                    cls = "next edit: other"
                lines = content_lines(res)
                L = edit_line(lines, a) if lines else None
                if L:
                    u = fn_unit(lines, L)
                    if u and s <= u[0] and u[1] <= e:
                        ul, rl = u[1] - u[0] + 1, e - s + 1
                        out[cls + " | inside one def"] += 1
                        tok[cls + " | inside one def"] += r["tok"]
                        if rl >= 1.5 * ul:
                            saved += r["tok"] * (1 - ul / rl)
                            saved_calls.add((r["run_key"], r["i"]))
                            out["  ... of which the def is <= 2/3 of the read (definition would be smaller)"] += 1
                            tok["  ... of which the def is <= 2/3 of the read (definition would be smaller)"] += r["tok"]
                        ex["def"].append((r, nxt, u))
                    else:
                        out[cls + " | edit site not in a def (attribute/DSL/module level)"] += 1
                        tok[cls + " | edit site not in a def (attribute/DSL/module level)"] += r["tok"]
                else:
                    out[cls + " | edit site not locatable in the read text"] += 1
                    tok[cls + " | edit site not locatable in the read text"] += r["tok"]
            out[cls] += 1
            tok[cls] += r["tok"]
            ex[cls].append((r, nxt))
    return dict(out=out, tok=tok, saved=saved, saved_calls=saved_calls, sym_reads=sym_reads, ex=ex)


# --------------------------------------------------------------------------
# Q4 range vs whole, and "not used"
# --------------------------------------------------------------------------
def idents(res):
    ids = set()
    for ln in res.get("outline") or []:
        m = re.search(r"(?:module|function|dsl_entity) (\S+)", ln)
        if m:
            ids.add(m.group(1))
    for m in re.finditer(r"defmodule ([A-Z][\w\.]+)", res.get("content") or ""):
        ids.add(m.group(1))
    return ids


def q4(runs):
    shape = collections.Counter()
    stok = collections.Counter()
    use = collections.Counter()
    cross = collections.Counter()
    crosstok = collections.Counter()
    utok = collections.Counter()
    ucar = collections.Counter()
    ex = collections.defaultdict(list)
    lines_read = []
    for v in runs:
        for j, r in enumerate(v):
            if r["tool"] != "read" or not ok(r):
                continue
            a, res = r["a"], rr(r)
            s, e = res.get("start_line") or 1, res.get("end_line") or 0
            whole = s == 1 and res.get("next_offset") is None
            explicit = (a.get("offset") not in (None, 0, 1)) or (a.get("limit") is not None)
            if whole and not explicit:
                sh = "whole file, no range given"
            elif whole:
                sh = "whole file (small; limit given)"
            elif s == 1:
                sh = "first page of a longer file"
            else:
                sh = "ranged (offset > 1)"
            shape[sh] += 1
            stok[sh] += r["tok"]
            lines_read.append(e - s + 1)
            p = res.get("path")
            mods = {m for m in idents(res) if len(m) > 8}
            acted = referenced = False
            for q in v[j + 1:]:
                blob = q["args"] or ""
                if q["tool"] in EDITS and q["a"].get("path") == p:
                    acted = True
                if q["tool"] == "read" and ok(q) and rr(q).get("path") == p:
                    acted = True
                if p in blob or (q["tool"] == "grep" and p.rsplit("/", 1)[0] in blob) or any(m in blob for m in mods):
                    referenced = True
            cls = "acted on or re-read" if acted else ("referenced only" if referenced else "no later call mentions it")
            grp = "whole file / first page" if s == 1 else "ranged (offset > 1)"
            cross[(grp, cls)] += 1
            crosstok[(grp, cls)] += r["tok"]
            use[cls] += 1
            utok[cls] += r["tok"]
            ucar[cls] += r["tok"] * (1 + r["rem"])
            ex[cls].append(r)
    return dict(shape=shape, stok=stok, cross=cross, crosstok=crosstok, use=use, utok=utok, ucar=ucar, ex=ex, lines=lines_read)


# --------------------------------------------------------------------------
# Q5 what the pattern says the model wanted: definition / references / content
# --------------------------------------------------------------------------
DEFALT = re.compile(r"^\s*(defmodule|defp?|defmacrop?|defdelegate|defstruct|defguardp?|defimpl|defprotocol|@callback|@spec)\b")
IDENT = re.compile(r"^[A-Za-z_][\w.?!]*$")


def alts(p):
    return [x for x in re.split(r"(?<!\\)\|", p or "")]


def unescape(x):
    return re.sub(r"\\(.)", r"\1", re.sub(r"\\b", "", x)).strip()


def grep_shape(a):
    p = a.get("pattern") or ""
    al = alts(p)
    if al and all(DEFALT.match(unescape(x)) for x in al):
        return "definition (def/defp/defmodule ...)"
    if al and all(IDENT.match(unescape(x)) for x in al):
        return "name (module/function/atom: references or definitions)"
    return "content (phrase, regex, structure)"


def q5(runs):
    c = collections.Counter()
    hits = collections.defaultdict(collections.Counter)
    ex = collections.defaultdict(list)
    for v in runs:
        for r in v:
            if r["tool"] != "grep" or not ok(r):
                continue
            sh = grep_shape(r["a"])
            c[sh] += 1
            nfiles = len(files_of(r))
            hits[sh]["0 files" if nfiles == 0 else "1 file" if nfiles == 1 else "2-5 files" if nfiles <= 5 else ">5 files"] += 1
            ex[sh].append(r)
    return dict(c=c, hits=hits, ex=ex)


# --------------------------------------------------------------------------
# cost context
# --------------------------------------------------------------------------
def cost_context(runs):
    tot = collections.Counter()
    tk = collections.Counter()
    carried = collections.Counter()
    steps = obs_only = 0
    gaps = []
    for v in runs:
        by_step = collections.defaultdict(list)
        for r in v:
            tot[r["tool"]] += 1
            tk[r["tool"]] += r["tok"]
            carried[r["tool"]] += r["tok"] * (1 + r["rem"])
            by_step[r["step"]].append(r)
        starts = [ts(by_step[s][0]) for s in sorted(by_step)]
        gaps += [b - a for a, b in zip(starts, starts[1:])]
        for s, rs in by_step.items():
            steps += 1
            obs_only += all(x["tool"] in OBS for x in rs)
    spent = sum(v[0]["budget_spent"] for v in runs)
    return dict(tot=tot, tk=tk, carried=carried, steps=steps, obs_only=obs_only, gaps=gaps, spent=spent)


# --------------------------------------------------------------------------
# report
# --------------------------------------------------------------------------
def report(name, runs):
    n_calls = sum(len(v) for v in runs)
    cc = cost_context(runs)
    O = sum(cc["tot"][t] for t in OBS)
    R, G, L = cc["tot"]["read"], cc["tot"]["grep"], cc["tot"]["glob"]
    otok = sum(cc["tk"][t] for t in OBS)
    alltok = sum(cc["tk"].values())
    ocar = sum(cc["carried"][t] for t in OBS)
    print(f"\n{'=' * 100}\n== VIEW {name}: {len(runs)} runs, {n_calls} calls; observation (read+grep+glob) = {O} ({pct(O, n_calls).strip()}) "
          f"[read {R}, grep {G}, glob {L}]\n{'=' * 100}")
    print(f"   result tokens (model-visible chars/4): observation {otok:,.0f} of {alltok:,.0f} = {pct(otok, alltok).strip()}; "
          f"read-weighted by the steps that carry them (tokens x later steps): observation {ocar:,.0f} "
          f"= {pct(ocar, cc['spent']).strip()} of the runs' budget_spent ({cc['spent']:,})")
    print(f"   steps {cc['steps']}, steps with observation calls only {cc['obs_only']} ({pct(cc['obs_only'], cc['steps']).strip()}); "
          f"median gap between step starts {statistics.median(cc['gaps']):.1f}s")

    a1 = q1(runs)
    print("\n-- Q1 exact redundancy")
    nR = sum(a1["reads"].values())
    for c in ("first", "first (after own edit)", "same digest, new lines (paging)", "same digest, partial overlap",
              "same digest, fully covered", "changed (own edit)", "changed (external)", "error"):
        k = a1["reads"][c]
        print(f"   read  {c:34s} {k:5d} {pct(k, nR)}  tokens {a1['rtok'][c]:9,.0f}  carried {a1['rcarry'][c]:11,.0f}")
    for c in sorted(a1["q"]):
        print(f"   {c:38s} {a1['q'][c]:5d}  tokens {a1['qtok'][c]:9,.0f}")
    if not a1["q"]:
        print("   grep/glob repeated with identical args: 0")
    ex_calls = len(a1["exact"])
    print(f"   => exact-redundant calls (pointer-answerable: digest-unchanged re-read, identical grep/glob result): "
          f"{ex_calls} = {pct(ex_calls, O).strip()} of observation calls; tokens "
          f"{a1['rtok']['same digest, fully covered'] + sum(v for k, v in a1['qtok'].items() if 'identical result' in k):,.0f} "
          f"= {pct(a1['rtok']['same digest, fully covered'] + sum(v for k, v in a1['qtok'].items() if 'identical result' in k), otok).strip()} of observation tokens")
    po = len(a1["overlap"])
    print(f"   => partial overlaps: {po} reads, {a1['overlap_tok']:,.0f} tokens of the overlapped lines "
          f"({pct(a1['overlap_tok'], otok).strip()} of observation tokens)")

    a2 = q2(runs)
    h = a2["heads"]
    print("\n-- Q2 chains (grep/glob, then within 1-2 later steps a read of one of its result files)")
    for t in ("grep", "glob"):
        okn = h[t + "_ok"]
        print(f"   {t:4s} ok {okn:5d}  empty {h[t + '_empty']:4d} ({pct(h[t + '_empty'], okn).strip()})  heads of a chain {h[t + '_chain']:4d} "
              f"({pct(h[t + '_chain'], okn).strip()})  [result was ONE file: {h[t + '_chain_unique']}, several: {h[t + '_chain_multi']}]")
    tails = a2["tails"]
    uniq = {k for k, (hd, nf, t) in tails.items() if nf == 1}
    print(f"   => tail reads of a chain: {len(tails)} = {pct(len(tails), O).strip()} of observation calls = {pct(len(tails), R).strip()} of reads")
    print(f"   => ... determined at head time (the head returned exactly one file): {len(uniq)} = {pct(len(uniq), O).strip()} of observation calls = {pct(len(uniq), R).strip()} of reads")
    print(f"   => reads whose window contains a hit line of the grep that preceded them: {len(a2['ranged_hit'])} = {pct(len(a2['ranged_hit']), R).strip()} of reads")
    # steps eliminated: a tail whose whole step is tails
    tail_steps = collections.defaultdict(int)
    allsteps = collections.defaultdict(int)
    for v in runs:
        for r in v:
            allsteps[(r["run_key"], r["step"])] += 1
            if (r["run_key"], r["i"]) in tails:
                tail_steps[(r["run_key"], r["step"])] += 1
    elim = sum(1 for k, n in tail_steps.items() if allsteps[k] == n)
    print(f"   => model steps a full merge would remove (steps holding only chain tails): {elim} = {pct(elim, cc['steps']).strip()} of all steps")

    print(f"   => dead ends: an empty grep/glob re-asked within 1-2 steps by the same tool, which then found something: "
          f"{len(a2['dead_retry'])} = {pct(len(a2['dead_retry']), O).strip()} of observation calls")
    deps_empty = sum(1 for v in runs for r in v if r["tool"] == "glob" and ok(r) and not files_of(r)
                     and "deps" in (r["a"].get("pattern") or "").split("/"))
    print(f"   => globs empty because the pattern sits under deps/ (the git-based glob never lists gitignored files): {deps_empty}")
    errs = collections.Counter(r["tool"] for v in runs for r in v if r["tool"] in OBS and not ok(r))
    print(f"   => calls the kit refused (not_found / grep_failed / outside_root; a path the model mistyped): "
          f"{sum(errs.values())} = {pct(sum(errs.values()), O).strip()} of observation calls ({dict(errs)})")
    a3 = q3(runs)
    print("\n-- Q3 symbol- / definition-targeted reads (the read, then the next edit of that same file before it is read again)")
    for c in sorted(k for k in a3["out"] if "|" not in k and not k.startswith("  ")):
        k = a3["out"][c]
        print(f"   {c:34s} {k:5d} {pct(k, R)} of reads  tokens {a3['tok'][c]:9,.0f}")
    for c in sorted(k for k in a3["out"] if "|" in k or k.startswith("  ")):
        print(f"      {c:100s} {a3['out'][c]:4d}  tokens {a3['tok'][c]:8,.0f}")
    print(f"   => reads a `definition` answer could have replaced (def inside the read, read >= 1.5x the def): {len(a3['saved_calls'])} "
          f"= {pct(len(a3['saved_calls']), R).strip()} of reads; tokens saved if answered by the def alone: {a3['saved']:,.0f} "
          f"= {pct(a3['saved'], otok).strip()} of observation tokens")

    a4 = q4(runs)
    print("\n-- Q4 range vs whole-file reads, and what became of them")
    nr = sum(a4["shape"].values())
    for c in ("whole file, no range given", "whole file (small; limit given)", "first page of a longer file", "ranged (offset > 1)"):
        print(f"   {c:34s} {a4['shape'][c]:5d} {pct(a4['shape'][c], nr)}  tokens {a4['stok'][c]:9,.0f} {pct(a4['stok'][c], sum(a4['stok'].values()))}")
    print(f"   lines per read: median {statistics.median(a4['lines'])}, mean {statistics.mean(a4['lines']):.0f}")
    tot_u = sum(a4["utok"].values())
    for c in ("acted on or re-read", "referenced only", "no later call mentions it"):
        print(f"   after the read: {c:28s} {a4['use'][c]:5d} {pct(a4['use'][c], nr)}  tokens {a4['utok'][c]:9,.0f} {pct(a4['utok'][c], tot_u)}  carried {pct(a4['ucar'][c], sum(a4['ucar'].values()))}")

    ol = [(r, len(json.dumps(rr(r)["outline"])) / 4) for v in runs for r in v
          if r["tool"] == "read" and ok(r) and rr(r).get("outline")]
    rt = sum(r["tok"] for v in runs for r in v if r["tool"] == "read")
    seen_o, rep_o = set(), 0
    for r, _ in ol:
        k = (r["run_key"], rr(r).get("path"), rr(r).get("digest"))
        rep_o += k in seen_o
        seen_o.add(k)
    print(f"   outline rides {len(ol)} reads ({pct(len(ol), R).strip()}), {sum(t for _, t in ol):,.0f} tokens = {pct(sum(t for _, t in ol), rt).strip()} of read tokens; re-sent for an unchanged file: {rep_o}")
    for grp in ("whole file / first page", "ranged (offset > 1)"):
        gt = sum(v for (g, _), v in a4["crosstok"].items() if g == grp)
        gn = sum(v for (g, _), v in a4["cross"].items() if g == grp)
        print(f"   {grp}: {gn} reads, {gt:,.0f} tokens ({pct(gt, otok).strip()} of observation tokens); " + "; ".join(
            f"{c} {a4['cross'][(grp, c)]} ({pct(a4['crosstok'][(grp, c)], gt).strip()} of its tokens)"
            for c in ("acted on or re-read", "referenced only", "no later call mentions it")))
    a5 = q5(runs)
    print("\n-- Q5 what the grep pattern asks for (definition / name / content) and how many files answer")
    ng = sum(a5["c"].values())
    for c in sorted(a5["c"], key=lambda x: -a5["c"][x]):
        print(f"   {c:58s} {a5['c'][c]:5d} {pct(a5['c'][c], ng)}   hits: " + ", ".join(f"{k} {v}" for k, v in a5["hits"][c].most_common()))

    # ---- coverage vs the threshold
    exact = a1["exact"]
    uniq_tails = uniq - exact
    A = exact | uniq_tails
    chain_tails = set(tails) - A
    ovl = {k for k, f in a1["overlap"].items() if f >= 0.5} - A - chain_tails
    defn = a3["saved_calls"] - A - chain_tails - ovl
    dead = a2["dead_retry"] - A - chain_tails - ovl - defn
    B = A | chain_tails | ovl | defn | dead
    tool_of = {(r["run_key"], r["i"]): r["tool"] for v in runs for r in v}

    def by_tool(members):
        c = collections.Counter(tool_of[k] for k in members)
        return f"reads {c['read']}/{R} ({pct(c['read'], R).strip()}), greps {c['grep']}/{G} ({pct(c['grep'], G).strip()}), globs {c['glob']}/{L} ({pct(c['glob'], L).strip()})"

    print("\n-- COVERAGE against the pre-stated threshold (router plausibly covers >= 30% of observation calls AND addresses a measurable cost)")
    print(f"   tier A  deterministic (a pure router resolves it; no model discretion): exact-redundant {len(exact)} + one-file chain tails {len(uniq_tails)} = {len(A)}")
    print(f"           = {pct(len(A), O).strip()} of observation calls, {pct(len(A), n_calls).strip()} of all calls; {by_tool(A)}")
    print(f"   tier B  generous upper bound (also EVERY chain tail {len(chain_tails)}, partial re-reads >=50% overlapped {len(ovl)}, "
          f"definition-answerable reads {len(defn)}, dead-end-then-retry {len(dead)}): {len(B)}")
    print(f"           = {pct(len(B), O).strip()} of observation calls, {pct(len(B), n_calls).strip()} of all calls; {by_tool(B)}")
    toks_A = a1["rtok"]["same digest, fully covered"] + sum(v for k, v in a1["qtok"].items() if "identical result" in k)
    toks_B = toks_A + a1["overlap_tok"] + a3["saved"]
    print(f"   measurable cost removed: calls A {len(A)} / B {len(B)} of {n_calls} ({pct(len(A), n_calls).strip()} / {pct(len(B), n_calls).strip()}); "
          f"steps (merge) {elim} of {cc['steps']} ({pct(elim, cc['steps']).strip()}); "
          f"direct result tokens A {toks_A:,.0f} / B {toks_B:,.0f} of {otok:,.0f} observation tokens ({pct(toks_A, otok).strip()} / {pct(toks_B, otok).strip()}), "
          f"of {alltok:,.0f} all result tokens ({pct(toks_A, alltok).strip()} / {pct(toks_B, alltok).strip()})")
    unused = {(r["run_key"], r["i"]) for r in a4["ex"]["no later call mentions it"]}
    C = B | unused
    print(f"   tier C  ceiling (also every read no later call mentions, {len(unused - B)} more): {len(C)} = {pct(len(C), O).strip()} of observation calls — "
          f"reachable only by deleting reads the model chose to make (deciding FOR it: steering, which /S3/S4 showed does not hold), not by routing")
    verdict_a = len(A) / O >= THRESHOLD if O else False
    verdict_b = len(B) / O >= THRESHOLD if O else False
    print(f"   threshold {THRESHOLD:.0%}: tier A {'PASSES' if verdict_a else 'fails'}; tier B (generous) {'PASSES' if verdict_b else 'fails'}")
    return dict(a1=a1, a2=a2, a3=a3, a4=a4, a5=a5, A=A, B=B, uniq=uniq, exact=exact, runs=runs)


def samples(res, runs):
    rnd = random.Random(11)
    print("\n" + "=" * 100 + "\n== 10 sampled rows for hand verification (view draws, seed 11): every classification below is a claim about the raw journal row\n" + "=" * 100)

    def short(r):
        a = {k: v for k, v in r["a"].items() if v not in (None, False)}
        return f"{r['run_key']} #{r['i']} step {r['step']} {r['tool']} {json.dumps(a)[:150]}"

    picks = []
    a1, a2, a3, a4 = res["a1"], res["a2"], res["a3"], res["a4"]
    for r in rnd.sample(a1["ex"]["same digest, fully covered"], min(2, len(a1["ex"]["same digest, fully covered"]))):
        picks.append(("exact re-read (same digest, lines already shown)", r, None))
    for hd, tl, n in rnd.sample([x for x in a2["ex"]["grep"] + a2["ex"]["glob"] if x[2] == 1], 2):
        picks.append((f"one-file chain: {hd['tool']} -> read", tl, hd))
    for hd, tl, n in rnd.sample([x for x in a2["ex"]["grep"] if x[2] > 1], 2):
        picks.append((f"multi-file chain ({n} files): grep -> read", tl, hd))
    for r, nxt in rnd.sample(a3["ex"]["next edit: symbol selector"], 2):
        picks.append(("read followed by a symbol-selector apply_edit", r, nxt))
    for r in rnd.sample(a4["ex"]["no later call mentions it"], 2):
        picks.append(("read nothing later mentions", r, None))
    for label, r, other in picks:
        res_ = rr(r)
        print(f"\n* {label}\n  {short(r)}")
        if r["tool"] == "read":
            print(f"  -> result: path={res_.get('path')} lines {res_.get('start_line')}-{res_.get('end_line')} of {res_.get('total_lines')} digest={str(res_.get('digest'))[:23]}")
        if other is not None:
            print(f"  paired with: {short(other)}")
            if other["tool"] in ("grep", "glob"):
                print(f"  -> head result files: {files_of(other)[:6]}{' ...' if len(files_of(other)) > 6 else ''}")


def main(path):
    runs = load(path)
    views = [
        ("named (sibling census windows; shell + catalog arms)", [v for v in runs.values() if in_windows(v, NAMED)]),
        ("draws (ds95..ds121, every arm)", [v for v in runs.values() if in_windows(v, DRAWS)]),
        ("post (every run with calls on/after 2026-12-10)", list(runs.values())),
    ]
    results = {}
    for name, rs in views:
        results[name] = report(name, rs)
    samples(results[views[1][0]], views[1][1])


if __name__ == "__main__":
    main(sys.argv[1])
