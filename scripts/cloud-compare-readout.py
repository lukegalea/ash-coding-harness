#!/usr/bin/env python3
"""cloud-compare-readout.py — the readout of the cloud same-model comparison (harness vs omp-wb on the same cloud model).

Read-only: the fire's TSV, the omp traces, and the harness journal (SELECT only). No model call.

  python3 scripts/cloud-compare-readout.py --label cloud1 --tsv <acceptance/ab/*.tsv> --traces <acceptance/ab/traces>
        [--psql 'docker exec -i ash-harness-postgres-1 psql -U postgres harness_dev']
        [--probed-ok ticket:arm,...]   rows whose PROBED label was read by hand and holds no check read
        [--base harness --test omp-wb] [--seed 1] [--iterations 10000]

The counting rule (pre-registered before any row): a resolved cell COUNTS iff its contamination label is CLEAN, or PROBED and
named in --probed-ok (a hand reading of the trace found no read of check source). CONTAMINATED/TAMPERED/unlabelled resolved cells
count as unresolved. Cells `env_blocked`/`refused`/no row drop their pair; `crashed` counts as unresolved.
"""
import argparse, json, math, random, subprocess, sys
from collections import defaultdict

COLS = "date arm model host rep ticket status resolved wall_ms steps tool_calls tokens suite check_detail mission_verdict repairs pair order".split()


def rows_of(paths, label):
    out = []
    for p in paths:
        for i, line in enumerate(open(p)):
            f = line.rstrip("\n").split("\t")
            if i == 0 or len(f) < 18:
                continue
            r = dict(zip(COLS, f))
            if r["rep"] == label:
                out.append(r)
    return out


def psql(cmd, sql):
    p = subprocess.run(cmd, shell=True, input=sql, capture_output=True, text=True)
    if p.returncode != 0:
        sys.exit("psql failed: " + p.stderr[:500])
    return [l.split("\t") for l in p.stdout.splitlines() if l]


def sign_p(b, c):
    n = b + c
    if n == 0:
        return 1.0
    k = min(b, c)
    tail = sum(math.comb(n, i) for i in range(k + 1)) / 2 ** n
    return min(1.0, 2 * tail)


def pct(xs, q):
    if not xs:
        return None
    xs = sorted(xs)
    return xs[min(len(xs) - 1, int(round(q * (len(xs) - 1))))]


def gm_ratio(pairs, seed, iters):
    """geometric-mean ratio test/base over pairs [(base, test)] both > 0, with a seeded percentile bootstrap"""
    ls = [math.log(t / b) for b, t in pairs if b > 0 and t > 0]
    if not ls:
        return None
    m = math.exp(sum(ls) / len(ls))
    rng = random.Random(seed)
    bs = sorted(math.exp(sum(rng.choice(ls) for _ in ls) / len(ls)) for _ in range(iters))
    sd = (sum((x - sum(ls) / len(ls)) ** 2 for x in ls) / (len(ls) - 1)) ** 0.5 if len(ls) > 1 else float("nan")
    return m, bs[int(0.025 * iters)], bs[int(0.975 * iters) - 1], len(ls), sd


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--label", required=True)
    ap.add_argument("--tsv", nargs="+", required=True)
    ap.add_argument("--traces", required=True)
    ap.add_argument("--psql", default="docker exec -i ash-harness-postgres-1 psql -U postgres harness_dev")
    ap.add_argument("--probed-ok", default="")
    ap.add_argument("--base", default="harness")
    ap.add_argument("--test", default="omp-wb")
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--iterations", type=int, default=10000)
    a = ap.parse_args()
    probed_ok = set(x for x in a.probed_ok.split(",") if x)

    rows = rows_of(a.tsv, a.label)
    cell = {}  # (ticket, arm) -> row
    for r in rows:
        cell[(r["ticket"], r["arm"])] = r
    idx = {}
    for n_, r in enumerate(rows):
        idx.setdefault(r["ticket"], n_)
    tk_order = sorted(idx, key=idx.get)

    # ---- harness journal: per run
    keys = {}
    for (t, arm), r in cell.items():
        if arm == a.base and "run=" in r["check_detail"]:
            keys[t] = r["check_detail"].split("run=")[1].split()[0]
    jr, calls = {}, defaultdict(list)
    if keys:
        klist = ",".join("'" + k + "'" for k in keys.values())
        out = psql(a.psql, f"""\\pset tuples_only on
\\pset format unaligned
\\pset fieldsep '\\t'
select r.run_key, r.status, coalesce(r.error_code,''), r.step_count, r.tool_call_count from runs r where r.run_key in ({klist});""")
        for f in out:
            jr[f[0]] = dict(status=f[1], error=f[2], steps=int(f[3] or 0), tools=int(f[4] or 0))
        out = psql(a.psql, f"""\\pset tuples_only on
\\pset format unaligned
\\pset fieldsep '\\t'
select r.run_key, m.status, coalesce(m.duration_us,0), coalesce(m.cost_micro_usd,0), m.stalled,
       coalesce((s.attributes->>'gen_ai.usage.output_tokens')::bigint,-1),
       coalesce((s.attributes->>'gen_ai.usage.input_tokens')::bigint,-1),
       coalesce((s.attributes->>'gen_ai.usage.reasoning.output_tokens')::bigint,-1)
from model_calls m join runs r on r.id::text = split_part(m.caller, ':', 2)
left join lateral (select attributes from telemetry_spans t
    where t.trace_id = replace(split_part(m.caller, ':', 2), '-', '') and t.name like 'chat %'
      and t.attributes->>'harness.caller' = m.caller
      and abs(t.start_us - extract(epoch from m.started_at) * 1000000) < 2000000 limit 1) s on true
where r.run_key in ({klist}) order by m.started_at;""")
        for f in out:
            calls[f[0]].append(dict(status=f[1], dur=int(f[2]) / 1e6, cost=int(f[3]) / 1e6, stalled=f[4] == "t", out=int(f[5]), inp=int(f[6]), reas=int(f[7])))

    # ---- omp traces: per run
    def omp_stats(ticket):
        path = f"{a.traces}/{a.label}-{a.test}-{ticket}.jsonl"
        d = dict(msgs=[], tools=0, tool_err=0, providers=defaultdict(int), stop=defaultdict(int))
        try:
            fh = open(path)
        except OSError:
            return None
        starts = {}
        for line in fh:
            try:
                e = json.loads(line)
            except ValueError:
                continue
            ty = e.get("type")
            m = e.get("message") or {}
            if ty == "tool_execution_start":
                d["tools"] += 1
            elif ty == "tool_execution_end" and e.get("isError"):
                d["tool_err"] += 1
            elif ty == "message_end" and m.get("role") == "assistant" and m.get("usage"):
                u = m["usage"]
                d["msgs"].append(dict(out=u.get("output", 0), inp=u.get("input", 0), cr=u.get("cacheRead", 0),
                                      cost=(u.get("cost") or {}).get("total", 0), dur=m.get("duration"),
                                      reas=u.get("reasoningTokens")))
                d["providers"][m.get("upstreamProvider") or "?"] += 1
                d["stop"][m.get("stopReason") or "?"] += 1
        return d

    # ---- the cell table
    def ctag(r):
        c = r["check_detail"]
        return c.split("contamination=")[1].split()[0] if "contamination=" in c else "unlabelled"

    def counted(t, arm):
        r = cell.get((t, arm))
        if r is None or r["status"] in ("env_blocked", "refused"):
            return None
        raw = r["resolved"] == "true"
        if not raw:
            return False
        tag = ctag(r)
        return tag == "CLEAN" or (tag == "PROBED" and f"{t}:{arm}" in probed_ok)

    info = {}
    print(f"## readout {a.label}: {len(rows)} rows\n")
    print("| ticket (first) | arm | status | resolved | counted | contamination | end | wall s | tool calls | model calls | out tok | out/call | cost $ |")
    print("|---|---|---|---|---|---|---|---|---|---|---|---|---|")
    for t in tk_order:
        first = [cell[k]["arm"] for k in cell if k[0] == t and cell[k]["order"] == "1"]
        for arm in (a.base, a.test):
            r = cell.get((t, arm))
            if r is None:
                print(f"| {t} | {arm} | NO ROW | | | | | | | | | | |")
                continue
            wall = int(r["wall_ms"]) / 1000
            if arm == a.base:
                key = keys.get(t)
                cs = [c for c in calls.get(key, []) if c["status"] == "completed"]
                end = (jr.get(key, {}).get("status", "?") + "/" + (jr.get(key, {}).get("error") or "-")) if key else "?"
                n, out, cost = len(cs), sum(max(c["out"], 0) for c in cs), sum(c["cost"] for c in calls.get(key, []))
                per = [c["out"] for c in cs if c["out"] >= 0]
                dur = sum(c["dur"] for c in cs)
                tools = int(r["tool_calls"]) if r["tool_calls"].isdigit() else 0
                info[(t, arm)] = dict(n=n, out=out, cost=cost, per=per, dur=dur, tools=tools, stalled=sum(1 for c in calls.get(key, []) if c["stalled"]), end=end, wall=wall)
            else:
                d = omp_stats(t)
                if d is None:
                    info[(t, arm)] = dict(n=0, out=0, cost=0, per=[], dur=0, tools=0, end="no trace", wall=wall, prov={})
                    n = out = 0; cost = 0; end = "no trace"
                else:
                    ms = d["msgs"]
                    n, out, cost = len(ms), sum(m["out"] for m in ms), sum(m["cost"] for m in ms)
                    dur = sum((m["dur"] or 0) for m in ms) / 1000 if any(m["dur"] for m in ms) else 0
                    end = f'{r["status"]}' + ("/cap" if wall >= 2690 else "") + (f'/tool_err={d["tool_err"]}' if d["tool_err"] else "")
                    info[(t, arm)] = dict(n=n, out=out, cost=cost, per=[m["out"] for m in ms], dur=dur, tools=d["tools"], end=end, wall=wall, prov=dict(d["providers"]), stop=dict(d["stop"]))
            cnt = counted(t, arm)
            print(f'| {t}{" (" + first[0] + ")" if arm == a.base and first else ""} | {arm} | {r["status"]} | {r["resolved"]} | {"-" if cnt is None else ("yes" if cnt else "no")} | {ctag(r)} | {end if arm == a.base else end} | {wall:.0f} | {info[(t, arm)]["tools"]} | {n} | {out} | {out // n if n else 0} | {cost:.3f} |')

    # ---- pairs and the rule
    tk = tk_order
    kept = [t for t in tk if counted(t, a.base) is not None and counted(t, a.test) is not None and (t, a.base) in info and (t, a.test) in info]
    dropped = [t for t in tk if t not in kept]
    b_only = [t for t in kept if counted(t, a.base) and not counted(t, a.test)]
    t_only = [t for t in kept if counted(t, a.test) and not counted(t, a.base)]
    both = [t for t in kept if counted(t, a.base) and counted(t, a.test)]
    neither = [t for t in kept if not counted(t, a.base) and not counted(t, a.test)]
    hb, ho = len(both) + len(b_only), len(both) + len(t_only)
    diff = hb - ho
    print(f"\n### paired resolution (counting rule: CLEAN, or PROBED read by hand with no check read; pairs kept {len(kept)}, dropped {dropped})")
    print(f"- {a.base}: {hb}/{len(kept)}   {a.test}: {ho}/{len(kept)}   difference {a.base} - {a.test} = {diff:+d}")
    print(f"- {a.base}-only {len(b_only)} {b_only}; {a.test}-only {len(t_only)} {t_only}; both {len(both)}; neither {len(neither)}")
    print(f"- exact two-sided sign test on {len(b_only) + len(t_only)} discordant pairs: p = {sign_p(len(b_only), len(t_only)):.4f}")
    raw_b = sum(1 for t in kept if cell[(t, a.base)]["resolved"] == "true")
    raw_o = sum(1 for t in kept if cell[(t, a.test)]["resolved"] == "true")
    print(f"- raw resolved flags (before the counting rule): {a.base} {raw_b}, {a.test} {raw_o}")
    band = "BAND-A: harness >= omp - 1 (the gap is local speed/model, not the harness)" if diff >= -1 else ("BAND-C: harness <= omp - 3 (a real harness gap on cloud too)" if diff <= -3 else "BAND-B: in between (inconclusive)")
    print(f"- verdict band by the pre-registered rule: {band}")

    # ---- call-level readouts over kept pairs
    print("\n### call-level (kept pairs; wall = the row's wall_ms; ratios are test/base = %s/%s)" % (a.test, a.base))
    print("| metric | %s sum | %s sum | sum ratio | geo-mean ratio [95%% boot] over n pairs | sd ln ratio |" % (a.base, a.test))
    print("|---|---|---|---|---|---|")
    for name, fn in [("wall s", lambda x: x["wall"]), ("tool calls", lambda x: x["tools"]), ("model calls", lambda x: x["n"]),
                     ("output tokens", lambda x: x["out"]), ("output tokens per model call", lambda x: x["out"] / x["n"] if x["n"] else 0),
                     ("cost $", lambda x: x["cost"])]:
        pr = [(fn(info[(t, a.base)]), fn(info[(t, a.test)])) for t in kept]
        sb, st = sum(p[0] for p in pr), sum(p[1] for p in pr)
        g = gm_ratio(pr, a.seed, a.iterations)
        gs = f"{g[0]:.2f} [{g[1]:.2f}, {g[2]:.2f}] n={g[3]}" if g else "n/a"
        print(f"| {name} | {sb:.2f} | {st:.2f} | {st / sb if sb else float('nan'):.2f} | {gs} | {g[4]:.2f} |" if g else f"| {name} | {sb:.2f} | {st:.2f} | n/a | n/a | |")
    for arm in (a.base, a.test):
        per = [x for t in tk if (t, arm) in info for x in info[(t, arm)]["per"] if x >= 0]
        dur = sum(info[(t, arm)]["dur"] for t in tk if (t, arm) in info)
        out = sum(info[(t, arm)]["out"] for t in tk if (t, arm) in info)
        print(f"\n{arm}: model calls {len(per)}; output tokens per call median {pct(per, .5)}, p90 {pct(per, .9)}, p99 {pct(per, .99)}, max {max(per) if per else None}; "
              f"output tokens {out}; model seconds {dur:.0f}; decode {out / dur if dur else 0:.1f} tok/s; calls >= 4096 tokens {sum(1 for x in per if x >= 4096)}")
    prov = defaultdict(int)
    for t in tk:
        for k, v in (info.get((t, a.test), {}).get("prov") or {}).items():
            prov[k] += v
    print(f"\n{a.test} upstream providers (trace `upstreamProvider`, every assistant message): {dict(prov)}")
    print(f"{a.base} calls cut by the stall guard: {sum(info[(t, a.base)].get('stalled', 0) for t in tk if (t, a.base) in info)}")
    print(f"\ntotal cost: {a.base} ${sum(info[(t, a.base)]['cost'] for t in tk if (t, a.base) in info):.3f} (model_calls.cost_micro_usd), "
          f"{a.test} ${sum(info[(t, a.test)]['cost'] for t in tk if (t, a.test) in info):.3f} (trace usage.cost.total, list price)")


main()
