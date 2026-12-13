#!/usr/bin/env python3
"""create_census.py — the write-door replay census (,
). READ-ONLY and stdlib-only: no model call, no fire; it reads a
journal dump on stdin/argv and prints a table.

    scripts/create-census.sh dump > /tmp/journal.jsonl   # on the gate host
    python3 scripts/create_census.py /tmp/journal.jsonl

Input: one JSON object per line {run_key, agent_key, status, seq, tool,
args, result, exit_code, recorded_at} (args/result are the journal's JSON
strings). Three views:

  named  the closed run-key ranges of ds95/ds100/ds106/ds115/ds121 (the 
         census's corpora, runs keyed by agent_key + run-key range)
  post   every journaled call recorded on/after 2026-12-10 (the post-apply_edit
         era; ~4.8k+ calls — the assignment's "~285 writes" order)
  all    the whole journal (rare-event questions: hand-written migrations)

Questions (assignment CREATE): (1) new file vs overwrite, how often the
clobber refusal fires; (2) what is created; (3) hand-written generated
artifacts (migrations/snapshots) vs `mix ash.codegen`; (4) scaffold share of
created Elixir files; (5) overwrites that apply_edit could have expressed.
The verdict line applies the pre-stated threshold: a router must plausibly
cover >= 30% of the tool's calls AND address a measurable cost.
"""
import collections
import json
import random
import re
import statistics
import sys

THRESHOLD = 0.30


def load(path):
    rows = []
    for line in open(path):
        r = json.loads(line)
        r["a"] = json.loads(r["args"]) if r["args"] else {}
        try:
            r["res"] = json.loads(r["result"]) if r["result"] else {}
        except Exception:
            r["res"] = {"_raw": r["result"]}
        r["day"] = r["recorded_at"][:10]
        r["n"] = int(re.search(r"-(\d+)$", r["run_key"]).group(1))
        rows.append(r)
    return rows


NAMED = [
    ("ds95", "coder-bench-intent", 1796944002, 1796946088),
    ("ds100", "coder-bench-wall", 1796949240, 1796951140),
    ("ds106c", "coder-bench-clauses", 1797009413, 1797014676),
    ("ds106w", "coder-bench-wall", 1797010000, 1797013000),
    ("ds115", "coder-bench-catalog", 1797026042, 1797027314),
    ("ds121", "coder-bench-catalog", 1797046084, 1797047767),
]
SHELL_ARMS = ("ds95", "ds100", "ds106c", "ds106w")
CATALOG_ARMS = ("ds115", "ds121")


def corpus(r):
    for label, key, lo, hi in NAMED:
        if r["agent_key"] == key and lo <= r["n"] <= hi:
            return label
    return "post-other" if r["day"] >= "2026-12-10" else "pre-12-10"


SCRATCH = re.compile(
    r"(^|/)(tmp|scratch)(/|_)|(^|/)(tmp|temp|zz|probe)[_.]|_(tmp|scratch|probe|temp)(_test)?\.exs?$"
    r"|migrate_(test_db|once|tmp|pending)|_migrate_test\.exs$|^/tmp"
)


def is_scratch(p):
    return bool(SCRATCH.search(p or ""))


def failed(r):
    res = r["res"]
    return res.get("ok") is False or ("error" in res and res.get("ok") is not True)


def kind(r):
    res = r["res"]
    if failed(r):
        return "error"
    rr = res.get("result", {})
    if rr.get("created"):
        return "created"
    if "diff" in rr:
        return "overwrite"
    return "other"


def ctype(r):
    p = r["a"].get("path") or ""
    c = r["a"].get("content", "")
    if is_scratch(p):
        return "scratch/probe"
    if "priv/repo/migrations" in p or "use Ecto.Migration" in c:
        return "migration"
    if "resource_snapshots" in p:
        return "snapshot"
    if re.search(r"use Ash\.Resource\.(Change|Validation|Preparation)|Ash\.Resource\.(Change|Validation)\b", c):
        return "ash change/validation"
    if re.search(r"use Ash\.Resource(,|\s|$)", c):
        return "ash resource"
    if "use Ash.Domain" in c:
        return "ash domain"
    if "ExUnit.Case" in c or "DataCase" in c or p.endswith("_test.exs"):
        return "test module"
    if p.endswith(".exs") and "config" in p:
        return "config"
    if p.endswith(".ex"):
        return "elixir module (other)"
    return "other"


def nlines(s):
    return len(s.split("\n")) if s else 0


def diffstats(r):
    d = r["res"].get("result", {}).get("diff", "")
    add = rem = hunks = 0
    for l in d.split("\n"):
        if l.startswith("@@"):
            hunks += 1
        elif l.startswith("+++") or l.startswith("---"):
            pass
        elif l.startswith("+"):
            add += 1
        elif l.startswith("-"):
            rem += 1
    return add, rem, hunks


def scaffold(c):
    nb = [l for l in c.split("\n") if l.strip()]
    sc = prose = 0
    in_doc = False
    for l in nb:
        s = l.strip()
        if in_doc:
            prose += 1
            if s.endswith('"""'):
                in_doc = False
            continue
        if s.startswith("@moduledoc") or s.startswith("@doc"):
            prose += 1
            if s.count('"""') == 1:
                in_doc = True
            continue
        if s.startswith("#"):
            prose += 1
            continue
        if re.match(r"(defmodule\b|use\s|alias\s|import\s|require\s|@behaviour|@impl)", s):
            sc += 1
    if nb and nb[-1].strip() == "end":
        sc += 1
    return len(nb), sc, prose


def generator_emittable(c):
    """Generous upper bound: what `mix ash.gen.resource` could emit without ticket knowledge."""
    nb = [l for l in c.split("\n") if l.strip()]
    sc = 0
    for l in nb:
        s = l.strip()
        if re.match(
            r"(defmodule\b|use\s|alias\s|import\s|require\s|postgres do|table\s|repo\s|domain:|data_layer:"
            r"|authorizers:|extensions:|uuid_primary_key|uuid_v7_primary_key|create_timestamp|update_timestamp|defaults\s)",
            s,
        ):
            sc += 1
    if nb and nb[-1].strip() == "end":
        sc += 1
    return len(nb), sc


def pct(a, b):
    return "%.1f%%" % (a / b * 100) if b else "n/a"


def main(path):
    full = load(path)
    for r in full:
        r["corp"] = corpus(r)
    byrun = collections.defaultdict(list)
    for r in full:
        byrun[r["run_key"]].append(r)
    for k in byrun:
        byrun[k].sort(key=lambda r: (r["recorded_at"], r["seq"] if r["seq"] is not None else 0))

    def after_edit_fail(r, window=3):
        seq = byrun[r["run_key"]]
        i = seq.index(r)
        p = r["a"].get("path")
        for q in seq[max(0, i - window) : i]:
            if q["tool"] in ("apply_edit", "edit", "edit_symbol", "rewrite") and failed(q) and p and p in json.dumps(q["a"]):
                return q
        return None

    views = {
        "named (ds95/ds100/ds106/ds115/ds121)": [r for r in full if r["corp"] in {n[0] for n in NAMED}],
        "post (>= 2026-12-10)": [r for r in full if r["day"] >= "2026-12-10"],
        "all-time": full,
    }

    for label, calls in views.items():
        W = [r for r in calls if r["tool"] == "write"]
        runs = {r["run_key"] for r in calls}
        n = len(W)
        print("=" * 78)
        print("VIEW %s: %d calls in %d runs; write %d (%s of calls), rewrite %d" % (
            label, len(calls), len(runs), n, pct(n, len(calls)), sum(1 for r in calls if r["tool"] == "rewrite")))
        # Q1
        kinds = collections.Counter(kind(r) for r in W)
        errs = collections.Counter((r["res"].get("error") or "").split(":")[0] for r in W if kind(r) == "error")
        print("Q1 new vs overwrite: created %d, overwrite %d, refused %d  %s" % (kinds["created"], kinds["overwrite"], kinds["error"], dict(errs)))
        clob = errs.get("exists_read_first", 0)
        print("   the clobber refusal (exists_read_first) fired %d/%d writes = %s; stale_file %d" % (clob, n, pct(clob, n), errs.get("stale_file", 0)))
        # Q2
        ok = [r for r in W if kind(r) != "error"]
        cre = [r for r in ok if kind(r) == "created"]
        ow = [r for r in ok if kind(r) == "overwrite"]
        print("Q2 created   :", dict(collections.Counter(ctype(r) for r in cre)))
        print("   overwritten:", dict(collections.Counter(ctype(r) for r in ow)))
        # Q3
        mig = [r for r in ok if ctype(r) in ("migration", "snapshot") and kind(r) == "created"]
        cmdl = [r for r in calls if r["tool"] in ("shell", "run")]
        cg = [r for r in cmdl if re.search(r"ash\.codegen|mix\.codegen|ash\.generate_migrations", r["args"] or "")]
        gen = [r for r in cmdl if re.search(r"ash\.gen\.", r["args"] or "")]
        print("Q3 hand-written generated artifacts (created under priv/repo/migrations or resource_snapshots): %d of %d writes (%s)"
              % (len(mig), n, pct(len(mig), n)))
        for r in mig:
            print("     %s %s" % (r["run_key"], r["a"]["path"]))
        print("   mix ash.codegen invocations: %d; mix ash.gen.* invocations: %d; hand-written:codegen = %d:%d"
              % (len(cg), len(gen), len(mig), len(cg)))
        # Q4
        lib = [r for r in cre if ctype(r) != "scratch/probe" and r["a"]["path"].endswith((".ex", ".exs"))]
        tot = sc = pr = 0
        per = []
        for r in lib:
            t, s, p = scaffold(r["a"]["content"])
            tot += t
            sc += s
            pr += p
            per.append(s / t if t else 0)
        if lib:
            print("Q4 created non-scratch Elixir files %d (%d non-blank lines): strict scaffold %s, prose (moduledoc/comments) %s, ticket logic %s; per-file median scaffold %.1f%%"
                  % (len(lib), tot, pct(sc, tot), pct(pr, tot), pct(tot - sc - pr, tot), statistics.median(per) * 100))
            for ty in ("test module", "ash resource", "ash change/validation"):
                rs = [r for r in lib if ctype(r) == ty]
                if not rs:
                    continue
                t = s = 0
                for r in rs:
                    a, b, _ = scaffold(r["a"]["content"])
                    t += a
                    s += b
                print("     %-22s n=%-3d scaffold %s" % (ty, len(rs), pct(s, t)))
            rs = [r for r in lib if ctype(r) == "ash resource"]
            if rs:
                t = s = 0
                for r in rs:
                    a, b = generator_emittable(r["a"]["content"])
                    t += a
                    s += b
                print("     ash resource, GENEROUS gen.resource-emittable bound: %s of %d lines (%d files, %d distinct paths)"
                      % (pct(s, t), t, len(rs), len({r["a"]["path"] for r in rs})))
        # Q5
        nsow = [r for r in ow if not is_scratch(r["a"].get("path"))]
        expr, leak = [], []
        for r in nsow:
            a, rm, h = diffstats(r)
            tl = nlines(r["a"]["content"])
            if h <= 3 and (a + rm) <= 0.25 * max(tl, 1):
                expr.append(r)
            if after_edit_fail(r):
                leak.append(r)
        print("Q5 non-scratch overwrites %d (%s of writes): apply_edit-expressible (<=3 hunks, <=25%% lines changed) %d; "
              "preceded (<=3 calls) by a failed edit on the same path %d" % (len(nsow), pct(len(nsow), n), len(expr), len(leak)))
        # scratch
        scr = [r for r in ok if is_scratch(r["a"].get("path"))]
        print("S  scratch/probe writes: %d of %d (%s); %d content-bytes share %s" % (
            len(scr), n, pct(len(scr), n), len(scr), pct(sum(len(r["a"].get("content", "")) for r in scr),
                                                         sum(len(r["a"].get("content", "")) for r in ok))))
        # union
        resource_creates = [r for r in cre if ctype(r) == "ash resource"]
        union = {id(r): r for r in expr + leak + mig}
        union_s = dict(union)
        for r in resource_creates:
            union_s[id(r)] = r
        tot_b = sum(len(r["a"].get("content", "")) for r in ok) or 1
        print("U  routable by ANY create-door router (expressible|after-failed-edit|hand-written artifact): %d = %s of writes, %s of write bytes"
              % (len(union), pct(len(union), n), pct(sum(len(r["a"]["content"]) for r in union.values()), tot_b)))
        print("   ... plus scaffold-able Ash resource creates: %d = %s of writes (threshold %.0f%%) -> %s" % (
            len(union_s), pct(len(union_s), n), THRESHOLD * 100, "PASS" if n and len(union_s) / n >= THRESHOLD else "FAILS the 30% coverage bar"))
        print("   routable writes per run: %.2f (of %.2f writes per run)" % (len(union_s) / max(len(runs), 1), n / max(len(runs), 1)))

    # arm comparison: shell arms vs catalog arms (scratch writes)
    print("=" * 78)
    print("ARMS (named corpora): scratch/probe writes, shell arms vs catalog arms")
    for lab, cs in (("shell arms ds95/ds100/ds106", SHELL_ARMS), ("catalog arms ds115/ds121", CATALOG_ARMS)):
        calls = [r for r in full if r["corp"] in cs]
        W = [r for r in calls if r["tool"] == "write" and kind(r) != "error"]
        runs = {r["run_key"] for r in calls}
        sc = [r for r in W if is_scratch(r["a"]["path"])]
        print("  %-30s runs %d, calls %d, writes %d (%.2f/run), scratch %d (%s of writes, %.2f/run)" % (
            lab, len(runs), len(calls), len(W), len(W) / len(runs), len(sc), pct(len(sc), len(W)), len(sc) / len(runs)))
        purposes = collections.Counter()
        for r in sc:
            c = r["a"].get("content", "")
            if "Ecto.Migrator" in c:
                purposes["migrate the test DB (catalog: mix.migrate)"] += 1
            elif "File.rm" in c:
                purposes["self-deleting cleanup (catalog: fs.rm)"] += 1
            elif "IO.inspect" in c or "IO.puts" in c:
                purposes["inspect/print probe (catalog: mix.eval)"] += 1
            else:
                purposes["tmp test / other probe"] += 1
        print("      purposes:", dict(purposes))

    # hand-verify sample
    print("=" * 78)
    print("10 SAMPLED WRITES (named corpora; seed 11) for hand verification")
    named_w = [r for r in full if r["corp"] in {n[0] for n in NAMED} and r["tool"] == "write"]
    random.seed(11)
    for r in random.sample(named_w, 10):
        a, rm, h = diffstats(r)
        c = r["a"].get("content", "")
        print("  %s %s digest=%s kind=%s class=%s scratch=%s lines=%d diff=+%d/-%d/h%d afterfail=%s" % (
            r["run_key"][-26:], r["a"]["path"], "Y" if r["a"].get("digest") else "N", kind(r), ctype(r),
            is_scratch(r["a"]["path"]), nlines(c), a, rm, h, bool(after_edit_fail(r))))
        print("      | " + c[:100].replace("\n", "\\n"))


if __name__ == "__main__":
    main(sys.argv[1])
