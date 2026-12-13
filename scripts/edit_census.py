#!/usr/bin/env python3
"""edit_census.py — the apply_edit failure census. READ-ONLY, stdlib-only: no model call, no fire.

    scripts/edit-census.sh dump > /tmp/edit.jsonl        # on a host that has the journal database (docker + postgres)
    python3 scripts/edit_census.py run /tmp/edit.jsonl   # anywhere

`dump` writes one JSON object per journaled tool call of every run that made
an apply_edit call on/after 2026-12-10, plus, for each apply_edit call, `raw`:
the arguments as the MODEL emitted them (before the action's Ash cast), read
back from the conversation history that the run's last model call carried
(model_calls.input, an Erlang term whose assistant tool_calls hold the raw
argument JSON). The journal's own `args` column is post-cast.

`run` prints the census: every failure classified, the recovery (does the
next apply_edit on the same path succeed, extra calls and a token estimate),
the raw argument shapes behind each class, and 10 hand-verification samples.
"""
import collections
import json
import random
import re
import statistics
import struct
import subprocess
import sys

SINCE = "2026-12-10"
PSQL = ["docker", "exec", "-i", "ash-harness-postgres-1", "psql", "-U", "postgres", "harness_dev", "-At"]


def psql(sql):
    return subprocess.run(PSQL + ["-c", sql], check=True, capture_output=True, text=True).stdout


# ----------------------------------------------------------------- dump

RAW_RE = re.compile(rb"apply_editw\targumentsm(....)", re.S)


def raw_apply_edit_args(blob):
    """Every apply_edit call's raw argument JSON in a model_calls.input term, in history order."""
    out = []
    for m in RAW_RE.finditer(blob):
        (n,) = struct.unpack(">I", m.group(1))
        body = blob[m.end() : m.end() + n]
        try:
            j = json.loads(body.decode("utf-8", "replace"))
            j = j.get("input", j) if isinstance(j, dict) else j
            if isinstance(j, str):
                j = json.loads(j)
            out.append(j if isinstance(j, dict) else {"_unparsed": str(j)[:200]})
        except Exception:
            out.append({"_unparsed": body[:200].decode("utf-8", "replace")})
    return out


def cast_norm(a):
    """The arguments as the action's Ash cast leaves them: strings trimmed, "" -> nil, nils dropped."""
    out = {}
    for k, v in (a if isinstance(a, dict) else {}).items():
        if isinstance(v, str):
            v = v.strip() or None
        if v is not None:
            out[k] = v
    return out


def dump():
    sql = (
        "select row_to_json(x) from (select r.run_key, r.agent_key, r.status, r.step_count, r.tool_call_count, "
        "r.prompt_tokens_used, r.output_tokens_used, t.seq, t.tool, t.args, t.result, t.exit_code, t.recorded_at "
        "from tool_calls t join runs r on r.id=t.run_id where r.run_key in (select r2.run_key from runs r2 "
        "join tool_calls t2 on t2.run_id=r2.id where t2.tool='apply_edit' and t2.recorded_at >= '%s') "
        "order by r.run_key, t.recorded_at, t.seq) x" % SINCE
    )
    rows = [json.loads(l) for l in psql(sql).splitlines() if l]
    byrun = collections.defaultdict(list)
    for r in rows:
        byrun[r["run_key"]].append(r)
    for k, v in byrun.items():
        v.sort(key=lambda r: (r["recorded_at"], r["seq"] if r["seq"] is not None else 0))
        t0, t1 = v[0]["recorded_at"].replace("T", " "), v[-1]["recorded_at"].replace("T", " ")
        hexs = psql(
            "select encode(input,'hex') from model_calls where started_at between '%s'::timestamp - interval '30 seconds' "
            "and '%s'::timestamp + interval '60 seconds' order by length(input) desc limit 1" % (t0, t1)
        ).strip()
        raws = raw_apply_edit_args(bytes.fromhex(hexs)) if hexs else []
        ae = [r for r in v if r["tool"] == "apply_edit"]
        # The model turn (agent step) of each call, from the governed invocation row (same post-cast args).
        invs = [
            json.loads(l)
            for l in psql(
                "select row_to_json(x) from (select i.step_seq, i.args from invocations i join runs r on r.id=i.run_id "
                "where r.run_key='%s' and i.target='Harness.ToolCall.kit_apply_edit' order by i.step_seq, i.id) x" % k
            ).splitlines()
            if l
        ]
        ipool = list(invs)
        for r in ae:
            want = cast_norm(json.loads(r["args"]))
            hit = next((i for i, q in enumerate(ipool) if cast_norm(q["args"]) == want), None)
            r["step_seq"] = ipool.pop(hit)["step_seq"] if hit is not None else None
        # Parallel tool calls in one step journal in an order the history need not share (and recorded_at has
        # one-second resolution): pair each journaled call with the unused raw call whose arguments, put through
        # the Ash cast (trim, "" -> nil, drop nils), equal the journaled ones.
        pool = list(raws)
        for r in ae:
            want = cast_norm(json.loads(r["args"]))
            hit = next((i for i, w in enumerate(pool) if cast_norm(w) == want), None)
            r["raw"] = pool.pop(hit) if hit is not None else None
            r["raw_n"] = len(raws)
    for k in sorted(byrun):
        for r in byrun[k]:
            print(json.dumps(r))


# ------------------------------------------------------------- analysis


def load(path):
    rows = []
    for line in open(path):
        r = json.loads(line)
        r["a"] = json.loads(r["args"]) if r["args"] else {}
        try:
            r["res"] = json.loads(r["result"]) if r["result"] else {}
        except Exception:
            r["res"] = {"_raw": r["result"]}
        rows.append(r)
    return rows


def failed(r):
    res = r["res"]
    return res.get("ok") is False or ("error" in res and res.get("ok") is not True)


def classify(r):
    e = str(r["res"].get("error", ""))
    if "old_text selector needs new_text" in e:
        return "old_text without new_text"
    if e.startswith("stale_file"):
        return "stale digest"
    if "apply_edit_route" in e and ("needs exactly one selector" in e or "takes exactly one selector" in e):
        return "selector count (none/many)"
    if e.startswith("apply_edit_route"):
        return "route: other"
    if "symbol_not_found" in e or "section_not_found" in e:
        return "selector not found (symbol/heading)"
    if e.startswith("no_match"):
        return "old_text not found"
    if e.startswith("no_change"):
        return "no_change"
    if "compile_errors" in e:
        return "compile errors (reverted)"
    if e.startswith(("parse_error", "syntax_error")):
        return "new source does not parse"
    if e.startswith("missing_source"):
        return "missing new_source"
    if e.startswith("not_found"):
        return "file not found"
    return "other: " + e[:40]


def shape(r):
    """Which fields the model really sent (non-null), from the raw arguments when present."""
    src = r.get("raw") if isinstance(r.get("raw"), dict) else r["a"]
    given = sorted(k for k, v in src.items() if v is not None and k not in ("path", "digest"))
    return "+".join(given) or "(none)"


SELECTORS = ("symbol", "heading", "pointer", "old_text")


def _blank(v):
    return v is None or (isinstance(v, str) and v.strip() == "")


def intent(r):
    """What the raw (pre-cast) call was trying to say."""
    raw = r["raw"]
    sel = [s for s in SELECTORS if not _blank(raw.get(s))]
    if sel == ["old_text"]:
        nt = raw.get("new_text")
        if isinstance(nt, str):
            return "deletion intent: new_text was %s (the cast nilled it)" % ("the empty string" if nt == "" else "whitespace-only")
        al = [f for f in ("new_source", "content") if not _blank(raw.get(f))]
        if len(al) == 1:
            return "replacement sent as %s (another field name)" % al[0]
        return "new_text omitted/null (the model forgot the replacement)"
    return "other"


def partition(r):
    c = r["cls"]
    if c == "old_text without new_text":
        i = r["intent"]
        return ("A. accepted now by construction (router no longer refuses)" if i.startswith(("deletion", "replacement sent"))
                else "B. teaching error rewritten (needs the model to follow it)")
    if c == "missing new_source" and r["raw"].get("symbol") and not _blank(r["raw"].get("new_text")):
        return "A. accepted now by construction (router no longer refuses)"
    if c.startswith("selector count") or c == "route: other":
        return "B. teaching error rewritten (needs the model to follow it)"
    if c == "stale digest":
        return "C. digest refusal enriched (needs the model to follow it)"
    return "D. not router-addressable (mechanism / content errors)"


def tok(s):
    return len(s or "") / 4.0


def main(path, run_range=None):
    """`run_range` = (lo, hi): only runs whose key ends in that epoch range (one draw)."""
    rows = load(path)
    if run_range:
        lo, hi = run_range
        rows = [r for r in rows if lo <= int(re.search(r"-(\d+)$", r["run_key"]).group(1)) <= hi]
    byrun = collections.defaultdict(list)
    for r in rows:
        byrun[r["run_key"]].append(r)
    ae_all = []
    for k, v in byrun.items():
        v.sort(key=lambda r: (r["recorded_at"], r["seq"] if r["seq"] is not None else 0))
        for i, r in enumerate(v):
            r["idx"] = i
        ae = [r for r in v if r["tool"] == "apply_edit"]
        for j, r in enumerate(ae):
            r["ae_idx"] = j
        ae_all += ae
    ae_all = [r for r in ae_all if r["recorded_at"] >= SINCE]
    if not ae_all:
        print("no apply_edit calls in range")
        return
    fails = [r for r in ae_all if failed(r)]
    print("apply_edit calls since %s: %d in %d runs; failed %d (%.1f%%)" % (
        SINCE, len(ae_all), len({r["run_key"] for r in ae_all}), len(fails), 100 * len(fails) / len(ae_all)))
    print("raw args recovered for %d/%d calls" % (sum(1 for r in ae_all if isinstance(r.get("raw"), dict)), len(ae_all)))

    # recovery: the next apply_edit on the same path (same run)
    for r in fails:
        seq = byrun[r["run_key"]]
        r["cls"] = classify(r)
        p = r["a"].get("path")
        nxt = None
        for q in seq[r["idx"] + 1 :]:
            if q["tool"] == "apply_edit" and q["a"].get("path") == p:
                nxt = q
                break
        r["next"] = nxt
        r["next_ok"] = bool(nxt) and not failed(nxt)
        # extra calls: every call between the failure and the next apply_edit on the path, inclusive (a fresh read etc.)
        if nxt:
            r["extra_calls"] = nxt["idx"] - r["idx"]
            between = seq[r["idx"] : nxt["idx"] + 1]
        else:
            r["extra_calls"] = None
            between = [r]
        r["between"] = between
        r["step_tokens"] = (r["prompt_tokens_used"] + r["output_tokens_used"]) / max(r["step_count"], 1)
        r["fail_payload_tok"] = tok(r["args"]) + tok(r["result"])

    by = collections.defaultdict(list)
    for r in fails:
        by[r["cls"]].append(r)
    print()
    hdr = "%-38s %4s %7s %9s %10s %10s" % ("class", "n", "next ok", "no retry", "extra calls", "est. tokens")
    print(hdr)
    for c, rs in sorted(by.items(), key=lambda kv: -len(kv[1])):
        ok = sum(1 for r in rs if r["next_ok"])
        noretry = sum(1 for r in rs if r["next"] is None)
        ex = [r["extra_calls"] for r in rs if r["extra_calls"] is not None]
        # token estimate: the failed call+error payload plus one more model step (mean prompt+output tokens/step of that run)
        # per extra call between the failure and the next edit on the path (one retry step at minimum).
        est = [r["fail_payload_tok"] + r["step_tokens"] * max(r["extra_calls"] or 1, 1) for r in rs]
        print("%-38s %4d %7d %9d %10s %10.0f" % (
            c, len(rs), ok, noretry, "%.1f" % statistics.mean(ex) if ex else "-", statistics.mean(est)))
    print("TOTAL failures %d; next apply_edit on the same path succeeds %d; no further apply_edit on that path %d" % (
        len(fails), sum(1 for r in fails if r["next_ok"]), sum(1 for r in fails if r["next"] is None)))

    print("\nBY ARM (agent_key): calls / failed")
    arms = collections.Counter(r["agent_key"] for r in ae_all)
    farms = collections.Counter(r["agent_key"] for r in fails)
    for a, n in arms.most_common():
        cl = collections.Counter(r["cls"] for r in fails if r["agent_key"] == a)
        print("  %-22s %4d / %3d (%.0f%%)  %s" % (a, n, farms[a], 100 * farms[a] / n, dict(cl.most_common(3))))

    print("\nRAW ARG SHAPES per class (fields the model actually sent, beyond path/digest)")
    for c, rs in sorted(by.items(), key=lambda kv: -len(kv[1])):
        sh = collections.Counter(shape(r) for r in rs)
        print("  %s: %s" % (c, dict(sh.most_common(6))))

    # ---- the old_text-without-new_text class: what the model sent, and what it did next
    cls = by.get("old_text without new_text", [])
    for r in fails:
        r["intent"] = intent(r)
    if cls:
        print("\nold_text without new_text — what the model actually sent (raw, before the Ash cast)")
        c = collections.Counter(r["intent"] for r in cls)
        for k, v in c.most_common():
            print("  %-70s %d" % (k, v))
        dele = [r for r in cls if r["intent"].startswith("deletion")]
        print("  after a deletion-intent refusal the model's next 4 calls were:")
        c2 = collections.Counter()
        for r in dele:
            seq = byrun[r["run_key"]]
            nxt = [q["tool"] for q in seq[r["idx"] + 1 : r["idx"] + 5]]
            if "write" in nxt:
                c2["fell back to a whole-file write (the  write leak)"] += 1
            elif any(q["tool"] in ("shell", "run") and failed(q) for q in seq[r["idx"] + 1 : r["idx"] + 5]):
                c2["tried a shell delete, refused"] += 1
            elif r["next"] is None:
                c2["no further apply_edit on the path"] += 1
            else:
                c2["re-edited the path another way"] += 1
        for k, v in c2.most_common():
            print("    %-62s %d" % (k, v))

    st = by.get("stale digest", [])
    if st:
        print("\nstale digest — where did the stale digest come from?")
        c = collections.Counter()
        for r in st:
            seq = byrun[r["run_key"]]
            p = r["a"].get("path")
            d = r["a"].get("digest")
            same_turn = [
                q
                for q in seq
                if q["tool"] == "apply_edit" and q is not r and r.get("step_seq") is not None
                and q.get("step_seq") == r["step_seq"] and q["a"].get("path") == p
            ]
            if same_turn:
                c["same-turn sibling: another apply_edit of the path in the SAME model turn (parallel edits share one digest)"] += 1
                continue
            hist = []
            for q in seq[: r["idx"]]:
                if (
                    q["tool"] in ("read", "apply_edit", "write", "rewrite")
                    and q["a"].get("path") == p
                    and not failed(q)
                    and (q.get("step_seq") is None or r.get("step_seq") is None or q["step_seq"] < r["step_seq"])
                ):
                    ds = re.findall(r"sha256:[0-9a-f]{64}", q["result"] or "")
                    if ds:
                        hist.append((q["tool"], ds[-1]))
            if not hist:
                c["no earlier-turn read/edit result on the path"] += 1
            elif hist[-1][1] == d:
                c["earlier turn: digest is the newest the model had (file moved by something else: shell/format/codegen/test)"] += 1
            else:
                c["earlier turn: digest is OLDER than a fresh one an earlier turn's %s result carried (ignored it)" % hist[-1][0]] += 1
        for k, v in c.most_common():
            print("  %-125s %d" % (k, v))
        reread = sum(1 for r in st if any(q["tool"] == "read" and q["a"].get("path") == r["a"].get("path") for q in r["between"]))
        print("  re-read between the failure and the next edit: %d/%d" % (reread, len(st)))

    # ---- proof partition: which failures does the change fix by construction
    print("\nPROOF PARTITION (router replay; the same cases are the fixture test/fixtures/apply_edit_replay.json)")
    part = collections.defaultdict(list)
    for r in fails:
        part[partition(r)].append(r)
    for k in ("A. accepted now by construction (router no longer refuses)", "B. teaching error rewritten (needs the model to follow it)", "C. digest refusal enriched (needs the model to follow it)", "D. not router-addressable (mechanism / content errors)"):
        rs = part.get(k, [])
        ex = [r["extra_calls"] for r in rs if r["extra_calls"] is not None]
        est = [r["fail_payload_tok"] + r["step_tokens"] * max(r["extra_calls"] or 1, 1) for r in rs]
        print("  %-62s n=%-3d (%.1f%% of calls)  mean extra calls %s  est tokens/failure %s  total est tokens %.0fk" % (
            k, len(rs), 100 * len(rs) / len(ae_all), "%.1f" % statistics.mean(ex) if ex else "-", "%.0f" % statistics.mean(est) if est else "-", sum(est) / 1000))
    runs_n = len({r["run_key"] for r in ae_all})
    allest = sum(r["fail_payload_tok"] + r["step_tokens"] * max(r["extra_calls"] or 1, 1) for r in fails)
    print("  all failures: est %.0fk tokens over %d runs = %.0fk/run (%.1f%% of those runs' tokens)" % (
        allest / 1000, runs_n, allest / 1000 / runs_n,
        100 * allest / sum({r["run_key"]: r["prompt_tokens_used"] + r["output_tokens_used"] for r in ae_all}.values())))

    # hand-verify sample
    print("\n10 SAMPLED FAILURES (seed 7) for hand verification")
    random.seed(7)
    for r in random.sample(fails, min(10, len(fails))):
        print("  %s #%d [%s] %s" % (r["run_key"][-30:], r["ae_idx"], r["cls"], r["a"].get("path")))
        print("     raw shape: %s | next on path: %s" % (shape(r), ("ok" if r["next_ok"] else "FAIL") + " after %s calls" % r["extra_calls"] if r["next"] else "none"))
        print("     error: %s" % str(r["res"].get("error"))[:130].replace("\n", " "))


# ------------------------------------------------------------ siblings


CENSUS_CUT = "2026-12-12T04:00"  # the apply_edit failure census' data cut: it counted 21 stale digests, 16 of them siblings


def siblings(path, fixture=None):
    """Same-turn sibling edits: the stale-digest refusals that
    have a same-step, same-path call carrying the SAME digest; the groups that raced (two `ok` from one input
    digest: a lost update); and, with `fixture`, the groups (real post-cast arguments) as the replay fixture."""
    by_run = collections.defaultdict(list)
    for r in load(path):
        if r["tool"] == "apply_edit" and r.get("step_seq") is not None:
            by_run[r["run_key"]].append(r)

    def outcome(r):
        if r["res"].get("ok"):
            return "ok"
        e = str(r["res"].get("error", ""))
        return "stale" if e.startswith("stale_file") else "error:" + e.split(":")[0]

    groups, stale, stale_sib, raced = [], 0, [], []
    for run, calls in sorted(by_run.items()):
        grouped = collections.OrderedDict()
        for r in calls:
            if outcome(r) == "stale":
                stale += 1
            if r["a"].get("digest"):
                grouped.setdefault((r["step_seq"], r["a"].get("path"), r["a"]["digest"]), []).append(r)
        for (step, p, _d), rs in grouped.items():
            if len(rs) < 2:
                continue
            oks = [r for r in rs if outcome(r) == "ok"]
            if len(oks) >= 2:
                raced.append((run, step, p, len(oks), len(rs)))
            stales = [r for r in rs if outcome(r) == "stale"]
            if not stales:
                continue
            stale_sib += [r["recorded_at"] for r in stales]
            groups.append({
                "run": run, "step": step, "path": p,
                "calls": [{
                    "old_text": r["a"].get("old_text"), "new_text": r["a"].get("new_text", ""),
                    "outcome": outcome(r), "census": r["recorded_at"] < CENSUS_CUT and outcome(r) == "stale",
                } for r in rs],
            })
    print("stale-digest refusals: %d; same-turn siblings among them (same step, path and digest): %d "
          "(%d at the apply_edit failure census cut)" % (stale, len(stale_sib), sum(1 for t in stale_sib if t < CENSUS_CUT)))
    print("groups where two or more edits were reported ok from ONE input digest (a lost update): %d" % len(raced))
    for g in raced:
        print("   %s step %s %s: %d ok of %d calls" % (g[0][-30:], g[1], g[2], g[3], g[4]))
    print("replay groups: %d, calls %d" % (len(groups), sum(len(g["calls"]) for g in groups)))
    if fixture:
        with open(fixture, "w") as f:
            json.dump(groups, f, indent=1, sort_keys=True)
            f.write("\n")
        print("wrote", fixture)


# ------------------------------------------------------------ the draw readout


def draw(path, rng):
    """The DIGEST-CHAIN draw readout over one draw's runs (`LO-HI`: the
    epoch suffix range of its run keys): stale refusals per apply_edit call, the siblings among them and
    whether a rebase should have happened (the refusal text says the old_text still occurs exactly once),
    the groups with two or more `ok` from one input digest that did not follow a sibling (lost updates),
    and the rebased calls with their fate."""
    lo, hi = rng
    by_run = collections.defaultdict(list)
    for r in load(path):
        m = re.search(r"-(\d+)$", r["run_key"])
        if r["tool"] == "apply_edit" and m and lo <= int(m.group(1)) <= hi:
            by_run[r["run_key"]].append(r)
    calls = [r for v in by_run.values() for r in v]
    if not calls:
        print("no apply_edit calls in range")
        return

    def ok(r):
        return r["res"].get("ok") is True

    def err(r):
        return str(r["res"].get("error", ""))

    stale = [r for r in calls if err(r).startswith("stale_file")]
    print("apply_edit calls %d in %d runs; failed %d; stale refusals %d (%.2f%% of calls)" % (
        len(calls), len(by_run), sum(1 for r in calls if not ok(r)), len(stale), 100 * len(stale) / len(calls)))

    def sibling_applied(r, v):
        return any(s is not r and s.get("step_seq") == r.get("step_seq") and s["a"].get("path") == r["a"].get("path")
                   and s["a"].get("digest") == r["a"].get("digest") and ok(s) for s in v)

    print("\nRULE 2: stale refusals that are same-turn siblings of an applied edit")
    should = 0
    for run, v in sorted(by_run.items()):
        for r in v:
            if err(r).startswith("stale_file") and sibling_applied(r, v):
                once = "still occurs exactly once" in err(r)
                should += once
                print("  %s step %s %s: %s" % (run[-30:], r.get("step_seq"), r["a"].get("path"),
                      "SHOULD HAVE REBASED (old_text still occurs exactly once)" if once else err(r)[-110:].replace("\n", " ")))
    print("  -> refusals a rebase should have prevented: %d" % should)

    print("\nRULE 3: groups of one turn, one path and one input digest with 2+ ok that did not follow a sibling")
    lost = 0
    for run, v in sorted(by_run.items()):
        g = collections.defaultdict(list)
        for r in v:
            if r.get("step_seq") is not None and r["a"].get("digest") and ok(r):
                g[(r["step_seq"], r["a"].get("path"), r["a"]["digest"])].append(r)
        for (step, p, _d), rs in g.items():
            plain = [r for r in rs if not (r["res"].get("result") or {}).get("rebased_over")]
            if len(plain) >= 2:
                lost += 1
                print("  LOST UPDATE: %s step %s %s: %d ok from one digest, %d unrebased" % (run[-30:], step, p, len(rs), len(plain)))
    print("  -> groups: %d" % lost)

    print("\nREBASED CALLS")
    rebased, attempts_failed, next_failed = [], [], []
    for run, v in sorted(by_run.items()):
        v.sort(key=lambda r: (r["recorded_at"], r["seq"] if r["seq"] is not None else 0))
        for i, r in enumerate(v):
            res = r["res"].get("result") or {}
            if ok(r) and res.get("rebased_over"):
                rebased.append((run, r))
                nxt = next((s for s in v[i + 1:] if s["a"].get("path") == r["a"].get("path")), None)
                if nxt is not None and not ok(nxt):
                    next_failed.append((run, r, nxt))
            elif not ok(r) and "rebased over" in json.dumps(r["res"]):
                attempts_failed.append((run, r))
    print("  rebased ok: %d; rebase attempts that failed on their own: %d; rebased edits whose path's next apply_edit failed: %d" % (
        len(rebased), len(attempts_failed), len(next_failed)))
    for run, r in rebased:
        res = r["res"]["result"]
        print("   ok   %s step %s %s over %s" % (run[-30:], r.get("step_seq"), r["a"].get("path"), res["rebased_over"]))
    for run, r in attempts_failed:
        print("   FAIL %s step %s %s: %s" % (run[-30:], r.get("step_seq"), r["a"].get("path"), err(r)[:140]))
    for run, r, nxt in next_failed:
        print("   NEXT-FAILED %s %s: next apply_edit: %s" % (run[-30:], r["a"].get("path"), err(nxt)[:140].replace("\n", " ")))


if __name__ == "__main__":
    if sys.argv[1] == "dump":
        dump()
    elif sys.argv[1] == "draw":
        lo, hi = sys.argv[3].split("-")
        draw(sys.argv[2], (int(lo), int(hi)))
    elif sys.argv[1] == "siblings":
        siblings(sys.argv[2], sys.argv[3] if len(sys.argv) > 3 else None)
    else:
        # run [dump.jsonl] [LO-HI]  (LO-HI: the epoch suffix range of one draw's run keys)
        rng = None
        if len(sys.argv) > 3:
            lo, hi = sys.argv[3].split("-")
            rng = (int(lo), int(hi))
        main(sys.argv[2], rng)
