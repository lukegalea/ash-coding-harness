#!/usr/bin/env python3
"""model_call_census.py — the model-call duration / stall census.
READ-ONLY and stdlib-only: no model call, no fire; it reads a journal dump and
prints tables. (Not `priv/bench/stall_census.exs`, which classifies one bench
invocation's calls; this is the whole-journal duration distribution.)

    scripts/model-call-census.sh dump > /tmp/stall.jsonl   # on the gate host
    python3 scripts/model_call_census.py /tmp/stall.jsonl [--limit-ms 60000]

Input: one JSON object per line, one per `model_calls` row, joined to its run
and (for a finished call) to its `chat` span: {caller, status, started_at
(epoch s), ttft_us, duration_us, finish_reason, run_key, agent_key,
in_tokens, out_tokens, reasoning_tokens}.

What it prints:
  1. per window (a stretch of work, split where the journal is idle for 30
     minutes): completed calls' duration and time-to-first-chunk p50 / p90 /
     p99 / max, calls over 60 / 120 / 280 s, and the calls that never
     finished (`streaming` rows: no usage, no finish reason, no span);
  2. the calls that never finished: how long until the same request was asked
     again, and whether that retry finished;
  3. the completed calls over 60 s: finish reason and token counts (long
     generations, or stalls that happened to end?);
  4. for stall limits N: the healthy calls that would have tripped it, and the
     wall a draw would have saved. An ESTIMATE: each stalled call costs N
     instead of the observed wait, and the retry is assumed to behave as the
     one that was observed.
"""
import datetime as dt
import json
import sys
from collections import defaultdict

IDLE_GAP_S = 30 * 60
LIMITS_S = (30, 45, 60, 90, 120, 180)
SINCE_1210 = 1796860800  # 2026-12-10 00:00Z
# The draws named in docs/design/bench-v3-and-instruments.md, by the epoch in their run keys (bench-<ticket>-<epoch>).
NAMED_DRAWS = [
    ("ds130 (harness arm, 12-12)", 1797051000, 1797058500),
    ("ds140 (v3-new, live when written)", 1797058500, 1797100000),
]


def pct(values, p):
    if not values:
        return None
    values = sorted(values)
    k = (len(values) - 1) * p / 100
    lo = int(k)
    hi = min(lo + 1, len(values) - 1)
    return values[lo] + (values[hi] - values[lo]) * (k - lo)


def fmt(x, nd=1):
    return "-" if x is None else f"{x:.{nd}f}"


def run_epoch(row):
    tail = (row.get("run_key") or "").rsplit("-", 1)[-1]
    return int(tail) if tail.isdigit() and len(tail) == 10 else 0


def load(path):
    rows = []
    with open(path) as fh:
        for line in fh:
            if line.strip():
                rows.append(json.loads(line))
    for r in rows:
        r["dur"] = r["duration_us"] / 1e6 if r.get("duration_us") is not None else None
        r["ttft"] = r["ttft_us"] / 1e6 if r.get("ttft_us") is not None else None
        r["seq"] = int(r["caller"].split(":")[2])
    rows.sort(key=lambda r: r["started_at"])
    return rows


def windows(rows):
    first = {}
    for r in rows:
        first.setdefault(r["run_key"], r["started_at"])
    label, prev, out = 0, None, {}
    for key, t0 in sorted(first.items(), key=lambda kv: kv[1]):
        if prev is not None and t0 - prev > IDLE_GAP_S:
            label += 1
        out[key] = label
        prev = t0
    return out


HEAD = ("window", "calls", "unfinished", "dur p50", "p90", "p99", "max", "ttft p50", "p90", "p99", "max",
        ">60s", ">120s", ">280s")


def stat_row(name, calls):
    done = [r for r in calls if r["status"] == "completed" and r["dur"] is not None]
    d = [r["dur"] for r in done]
    t = [r["ttft"] for r in done if r["ttft"] is not None]
    return (
        name, len(calls), sum(r["status"] != "completed" for r in calls),
        fmt(pct(d, 50)), fmt(pct(d, 90)), fmt(pct(d, 99)), fmt(max(d) if d else None),
        fmt(pct(t, 50)), fmt(pct(t, 90)), fmt(pct(t, 99)), fmt(max(t) if t else None),
        sum(x > 60 for x in d), sum(x > 120 for x in d), sum(x > 280 for x in d),
    )


def table(head, rows):
    cells = [head] + [tuple(str(c) for c in r) for r in rows]
    widths = [max(len(str(r[i])) for r in cells) for i in range(len(head))]
    for n, r in enumerate(cells):
        print("  " + "  ".join(str(c).ljust(w) if i == 0 else str(c).rjust(w)
                               for i, (c, w) in enumerate(zip(r, widths))))
        if n == 0:
            print("  " + "  ".join("-" * w for w in widths))


def stalls_of(rows):
    """Each never-finished call and the next row of its run (the same request, asked again)."""
    by_run = defaultdict(list)
    for r in rows:
        by_run[r["run_key"]].append(r)
    out = []
    for calls in by_run.values():
        calls.sort(key=lambda r: r["started_at"])
        for i, r in enumerate(calls):
            if r["status"] == "completed":
                continue
            nxt = calls[i + 1] if i + 1 < len(calls) else None
            again = nxt if nxt and nxt["seq"] == r["seq"] else None
            out.append({"row": r, "again": again,
                        "lost": nxt["started_at"] - r["started_at"] if nxt else None})
    return sorted(out, key=lambda s: s["row"]["started_at"])


def main(argv):
    rows = load(argv[1])
    limit_s = (int(argv[argv.index("--limit-ms") + 1]) if "--limit-ms" in argv else 60_000) / 1000
    win = windows(rows)
    stamp = lambda t: dt.datetime.fromtimestamp(t, dt.timezone.utc).strftime("%m-%d %H:%M")
    names = {}
    for w in sorted(set(win.values())):
        members = [r for r in rows if win[r["run_key"]] == w]
        arms = sorted({r["agent_key"].replace("coder-bench-", "") for r in members})
        names[w] = (f"w{w:02d} {stamp(min(r['started_at'] for r in members))}.."
                    f"{stamp(max(r['started_at'] for r in members))} {','.join(arms)}")

    print(f"model_calls rows: {len(rows)}; completed {sum(r['status'] == 'completed' for r in rows)}; "
          f"never finished {sum(r['status'] != 'completed' for r in rows)}\n")

    print("1. Per window (seconds; durations and times to first chunk of completed calls)")
    table(HEAD, [stat_row(names[w], [r for r in rows if win[r["run_key"]] == w]) for w in sorted(names)]
          + [stat_row("ALL", rows), stat_row("since 12-10", [r for r in rows if r["started_at"] >= SINCE_1210])]
          + [stat_row(name, [r for r in rows if lo <= run_epoch(r) <= hi]) for name, lo, hi in NAMED_DRAWS])
    tails = [r["dur"] - r["ttft"] for r in rows
             if r["status"] == "completed" and r["dur"] is not None and r["ttft"] is not None]
    print(f"\n  after the first chunk (duration - ttft): p50 {fmt(pct(tails, 50), 2)}  "
          f"p99 {fmt(pct(tails, 99), 2)}  p99.9 {fmt(pct(tails, 99.9), 2)}  max {fmt(max(tails), 2)}")

    print("\n2. Calls that never finished (no usage, no finish reason, no chat span)")
    st = stalls_of(rows)
    table(("window", "run", "step seq", "asked again after s", "retry finished", "retry dur s"),
          [(names[win[s["row"]["run_key"]]].split(" ")[0], s["row"]["run_key"][6:-11], s["row"]["seq"],
            fmt(s["lost"]), "-" if not s["again"] else ("yes" if s["again"]["status"] == "completed" else "stalled again"),
            fmt(s["again"]["dur"]) if s["again"] else "-") for s in st])
    lost = [s["lost"] for s in st if s["lost"] is not None]
    again = [s["again"] for s in st if s["again"]]
    print(f"\n  {len(st)} never-finished calls; {len(lost)} asked again, after p50 {fmt(pct(lost, 50))} s "
          f"(min {fmt(min(lost))}, max {fmt(max(lost))}); {sum(a['status'] == 'completed' for a in again)} of "
          f"{len(again)} same-step retries finished; {fmt(sum(lost), 0)} s waited in all")

    print("\n3. Completed calls over 60 s: finish reason and tokens")
    slow = [r for r in rows if r["status"] == "completed" and r["dur"] is not None and r["dur"] > 60]
    reasons = defaultdict(int)
    for r in slow:
        reasons[r.get("finish_reason")] += 1
    outs = [r["out_tokens"] for r in slow if r.get("out_tokens") is not None]
    reas = [r["reasoning_tokens"] for r in slow if r.get("reasoning_tokens") is not None]
    print(f"  {len(slow)} calls: finish reasons {dict(reasons)}; output tokens p50 {fmt(pct(outs, 50), 0)} "
          f"max {fmt(max(outs) if outs else None, 0)}; reasoning tokens p50 {fmt(pct(reas, 50), 0)} "
          f"max {fmt(max(reas) if reas else None, 0)} ({len(outs)} with a span); "
          f"zero-token calls: {sum((r.get('out_tokens') or 0) == 0 for r in slow)}")

    print("\n4. Stall limits: healthy calls that would trip, and the wall saved (estimate)")
    done = [r for r in rows if r["status"] == "completed" and r["dur"] is not None]
    post = [r for r in done if r["started_at"] >= SINCE_1210]
    waits = [s["lost"] for s in st if s["lost"] is not None]
    count = lambda calls, n: f"{sum(r['dur'] > n for r in calls)} ({100 * sum(r['dur'] > n for r in calls) / max(len(calls), 1):.2f}%)"
    table(("limit s", "healthy calls over it", "since 12-10", "wall saved over all stalls, s"),
          [(n, count(done, n), count(post, n), fmt(sum(max(0.0, w - n) for w in waits), 0)) for n in LIMITS_S])

    for name, lo, hi in NAMED_DRAWS:
        members = [r for r in rows if lo <= run_epoch(r) <= hi]
        if not members:
            continue
        mine = [s for s in st if s["row"] in members and s["lost"] is not None]
        if not mine:
            continue
        waited = sum(s["lost"] for s in mine)
        saved = sum(max(0.0, s["lost"] - limit_s) for s in mine)
        print(f"\n  {name}: {len(members)} calls, {len({r['run_key'] for r in members})} runs, "
              f"{len(mine)} stalled, {fmt(waited, 0)} s waited. With a {limit_s:.0f} s limit and the "
              f"observed retries: {fmt(saved, 0)} s saved (ESTIMATE, not a measurement).")


if __name__ == "__main__":
    main(sys.argv)
