#!/usr/bin/env python3
"""lease-census.py — steps that were requested more than once because of the 300 s step lease.
READ-ONLY, stdlib only.

  scripts/lease-census.sh dump [from=..] [to=..] > dup_calls.psv
  python3 scripts/lease-census.py dup_calls.psv [--minus-model SUBSTR]

One group = one (run, step seq) with more than one model_calls row. The vendor claims the step again once its lease
(`claim_step`, 300 s) has run out while the first call is still decoding, so the repeats start ~300 s apart. Which call
WINS is fixed by the fence: the step's write (`record_step`) is refused unless its epoch is the run's current one, so
the call of the LAST claim is journaled and every earlier call, finished or not, is thrown away (`:superseded`).

Instrument caveat: a row keeps the model label it was OPENED with, and a call that never finished keeps it for good: a cloud
(OpenRouter) stall can read as the local model's id. A group is therefore classified by its LAST row's model, the call that finished.
Also: when two rows of one caller overlap, `Telemetry.Writer` puts the stop event's `duration_us` and
`usage` on the wrong row (the row's own `completed_at` is right: it is the stop time of that call, checked against the
Oban step jobs). This script therefore times a call by completed_at - started_at and re-pairs the journal's
(duration, usage) values to the rows by nearest duration; a row with no completed_at never finished.
"""
import struct
import sys
from collections import OrderedDict


def etf_map(h):
    b = bytes.fromhex(h)
    def d(i):
        t = b[i]; i += 1
        if t == 116:
            n = struct.unpack('>I', b[i:i + 4])[0]; i += 4; m = {}
            for _ in range(n):
                k, i = d(i); v, i = d(i); m[k] = v
            return m, i
        if t in (119, 115):
            n = b[i]; return b[i + 1:i + 1 + n].decode(), i + 1 + n
        if t in (100, 118):
            n = struct.unpack('>H', b[i:i + 2])[0]; return b[i + 2:i + 2 + n].decode(), i + 2 + n
        if t == 97:
            return b[i], i + 1
        if t == 98:
            return struct.unpack('>i', b[i:i + 4])[0], i + 4
        raise ValueError(t)
    return d(1)[0] if h else {}


def load(path, minus):
    rows = []
    for line in open(path):
        p = line.rstrip('\n').split('|')
        if len(p) < 18 or (minus and minus in p[2]):
            continue
        rows.append(dict(run=p[0], seq=int(p[1]), model=p[2], status=p[3], attempt=int(p[4]), t0=float(p[6]), t1=float(p[7]),
                         dur=int(p[8]) / 1e6, fin=p[9], usage=etf_map(p[10]), id=p[11], journaled=int(p[12]),
                         match=p[13], run_status=p[14], job=float(p[17]) if p[17] else None))
    groups = OrderedDict()
    for r in rows:
        groups.setdefault((r['run'], r['seq']), []).append(r)
    return groups


def repair(calls):
    """True duration per row (completed - started); (duration_us, usage) pairs matched to rows by nearest duration."""
    done = [c for c in calls if c['t1'] > 0 and c['status'] == 'completed']
    pairs = sorted([(c['dur'], c['usage'], c['fin']) for c in calls if c['dur'] >= 0 and c['usage']], key=lambda x: x[0])
    for c in calls:
        c['true'] = c['t1'] - c['t0'] if c['t1'] > 0 else None
        c['u'] = {}
        c['fin'] = ''
    for c, (_, u, fin) in zip(sorted(done, key=lambda c: c['true']), pairs):
        c['u'], c['fin'] = u, fin


def main(argv):
    minus = argv[argv.index('--minus-model') + 1] if '--minus-model' in argv else None
    groups = load(argv[1], minus)
    n_calls = extra = 0
    wasted_s = wasted_tok = 0
    bad = 0
    verified = contradicted = untestable = 0
    job_ok = job_bad = job_none = 0
    bymodel = {}
    dup_s = dup_n = 0   # calls started by a re-claim (claim >= 2) that finished: the decode the lease added
    waited = [0, 0]   # groups whose first call never finished, and the seconds until the step was claimed again
    delay = []   # per group whose first call finished (not at the output cap): winner's end - first call's end
    print('%-34s %4s %-5s  calls (start +s, wall s, finish, out tok)  -> winner' % ('run', 'step', 'jrnl'))
    for (run, seq), calls in groups.items():
        repair(calls)
        calls.sort(key=lambda c: c['t0'])
        claim = 0
        for c in calls:
            claim += c['attempt'] == 1
            c['claim'] = claim
        last = [c for c in calls if c['claim'] == claim]
        winner = last[-1] if last[-1]['t1'] > 0 and last[-1]['status'] == 'completed' else None
        base = calls[0]['t0']
        parts = []
        for c in calls:
            out = c['u'].get('output_tokens')
            parts.append('%s+%d %s %s %s' % ('' if c['attempt'] == 1 else 'r%d' % c['attempt'], round(c['t0'] - base), ('%ds' % round(c['true'])) if c['true'] is not None else 'NEVER',
                                           c['fin'] or '-', out if out is not None else '?'))
        firsts = [c for c in calls if c['attempt'] == 1]
        gaps = [round(b['t0'] - a['t0']) for a, b in zip(firsts, firsts[1:])]
        extra += claim - 1
        n_calls += len(calls)
        for c in calls:
            if c['claim'] < claim and c['true'] is not None and c['status'] == 'completed':
                wasted_s += c['true']
                wasted_tok += c['u'].get('output_tokens') or 0
        m = bymodel.setdefault(calls[-1]['model'].split(' (')[0], dict(groups=0, extra=0, fin=0, never=0, secs=0, toks=0, other=0))
        m['groups'] += 1
        m['extra'] += claim - 1
        if any(not 290 <= g <= 320 for g in gaps):
            m['other'] += 1
        for c in calls:
            if c['claim'] < claim:
                if c['true'] is not None and c['status'] == 'completed':
                    m['fin'] += 1
                    m['secs'] += c['true']
                    m['toks'] += c['u'].get('output_tokens') or 0
                else:
                    m['never'] += 1
        for c in calls:
            if c['claim'] >= 2 and c['true'] is not None and c['status'] == 'completed':
                dup_s += c['true']
                dup_n += 1
        first = calls[0]
        if first['t1'] == 0 and first['status'] != 'completed' and gaps:
            waited[0] += 1
            waited[1] += gaps[0]
        if (winner and first is not winner and first['t1'] > 0 and first['status'] == 'completed'
                and first['fin'] != 'length'):
            delay.append((run, seq, winner['t1'] - first['t1']))
        if calls[0]['journaled'] > 1:
            bad += 1
        hits = [c for c in calls if c['match'] not in ('', '0')]
        if not hits:
            untestable += 1
        elif hits and all(c['claim'] == claim for c in hits):
            verified += 1
        else:
            contradicted += 1
        for c in calls:
            if c['job'] is None or c['t1'] == 0:
                job_none += 1
            elif abs(c['job'] - c['t1']) < 2:
                job_ok += 1
            else:
                job_bad += 1
        match = ''.join('Y' if c['match'] not in ('', '0') else ('n' if c['match'] == '0' else '.') for c in calls)
        print('%-34s %4d %-5s  %s  -> last claim %s; text match %s; gaps %s' % (
            run[:34], seq, calls[0]['journaled'], ' | '.join(parts),
            'completed' if winner else 'never finished', match, gaps))
    print('\ngroups %d, calls %d, extra calls %d; groups with >1 journaled assistant step: %d' % (len(groups), n_calls, extra, bad))
    print('journaled step is the LAST claim\'s answer (text found in the journal): %d groups; found for another call: %d; '
          'untestable (no text, quotes, or run ended first): %d' % (verified, contradicted, untestable))
    print('model_calls.completed_at vs the Oban step job\'s completed_at (< 2 s apart): %d rows agree, %d disagree, %d not comparable'
          % (job_ok, job_bad, job_none))
    print('\n%-40s %6s %6s %12s %14s %9s %9s %s' % ('by model', 'groups', 'extra', 'discarded ok', 'discarded NEVER', 'model s', 'out tok', 'groups with a gap outside 290-320 s'))
    for k, m in sorted(bymodel.items()):
        print('%-40s %6d %6d %12d %14d %9d %9d %d' % (k, m['groups'], m['extra'], m['fin'], m['never'], round(m['secs']), m['toks'], m['other']))
    if delay:
        print('steps whose FIRST call finished its answer (not at the cap) but was superseded: %d; the journaled step came %d s later in total'
              ' (mean %d s, max %d s; an upper bound on the wall lost: concurrent calls slow each other)'
              % (len(delay), round(sum(d for _, _, d in delay)), round(sum(d for _, _, d in delay) / len(delay)), round(max(d for _, _, d in delay))))
    if waited[0]:
        print('steps whose first call never finished (a dead or stalled stream): %d; the run waited %d s in all for the lease to lapse'
              % (waited[0], waited[1]))
    print('decode the re-claims added (calls of claim 2, 3, ... that finished): %d calls, %d s' % (dup_n, round(dup_s)))
    print('discarded (non-last) calls that finished: %d s of model time, %d output tokens (rows without usage count 0)'
          % (round(wasted_s), wasted_tok))


if __name__ == '__main__':
    main(sys.argv)
