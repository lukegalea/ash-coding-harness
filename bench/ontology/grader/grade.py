#!/usr/bin/env python3
"""Grader for the procure-to-pay ontology missions. Drives a candidate only through the port contract (`bin/p2p`,
docs/design/p2p-port-contract.md) and scores business outcomes, never code.

    python3 grade.py --repo CANDIDATE --keys KEYS.json --keys-sha256 HEX --slice SLICE_DIR
                     --pg postgres://u:p@host [--db NAME] [--stages 1,2,3] [--jobs 4] [--out RESULT.json]

Stage 1: the import report (counts, nothing rejected, a second import changes nothing), then each CQ instance: the
answer equals the key under its template's answer type (templates.json), and the evidence holds the key's minimal
support, at most max(floor, factor x |support|) addresses (the template's `over_cite`), every address resolving in
the slice. Stage 2: scripted scenarios through the CLI; the before/after checks are the three state checks
(`state_unchanged`, `state_count_delta`, `state_transition`), keyed by the subject's source key. Stage 3: the
change-round scenarios, the operator page in a real browser (Chromium via Playwright), and the designated stage-1/2
regression subset on a fresh store.

Every instance gets one verdict row: `in`, `out` (measured and wrong) or `unknown` (not measured: no candidate, a
failed setup or import, a timeout, no parseable output, no answer, an answer of null (a gap), a key that moved or
does not fit its template, an unmet presupposition, evidence not returned, a browser failure). `unknown` is never
`in`. Each row carries the grader's version and the SHA-256 of its source and templates. Same inputs, same bytes.

An ask that cannot answer prints a null answer, no evidence and a gap kind (`unreadable`, `failed`, `erased`,
`not_recorded`, `archived`). A null answer is `unknown`, never `out`, and the row's `why` names the kind
(`gap: <kind>`; when no kind the port defines was given, `gap: unknown kind`). A key instance whose answer is null
expects a gap and names the kind it expects in its own `gap` field: `in` only when the run answers null with the
same kind, `unknown` on another kind or on none, `out` when the run answers where none should exist; such an
 instance's evidence is not checked.

 A member type ending in `?` (`label?`, `bool?`, `money?`, ...) is one the mission marks nullable inside an
 otherwise answered record (CQ-1.10's `before_clear` is null unless both events exist): null equals
 null, a value compares by the type without the `?`, and a value against null is a measured miss. Two nulls are
 different things: a null ANSWER is a gap and grades by the key's `gap` field (above); a null MEMBER of a `T?`
 type is a value of that type and compares equal only to null.

 Isolation: the grader refuses to grade (exit 3, nothing written) when the candidate's code is loaded in its process
(a module from outside the interpreter's library, its site packages and the grader's own directory, or from the
candidate's tree, or compiled in memory; the candidate's tree on sys.path), when its own files, keys or slice lie in
the candidate's tree, or when a process runs from the candidate's tree beside it, other than the calls it makes
through the port. It checks before it grades and again before it writes, and names what it saw. `--self-check` (a
candidate's own example check, run from inside its tree) skips the check and marks every row as not of record.
"""
import argparse, concurrent.futures as cf, csv, hashlib, json, os, site, socket, subprocess, sys, sysconfig, time
from decimal import Decimal
from urllib.parse import quote, unquote

VERSION = "2.1.1"
SOURCE = os.path.realpath(__file__)
HERE = os.path.dirname(SOURCE)
TEMPLATES = os.path.join(HERE, "templates.json")
WEIGHTS = {"stage1": 0.25, "stage2": 0.30, "stage3": 0.45}
TIMEOUT = 180
EXIT_REFUSED = 3
CHECK_NAMES = {"unchanged": "state_unchanged", "count_delta": "state_count_delta",
               "attribute_transition": "state_transition", "same_as": "replay", "browser": "page"}
GAP_KINDS = frozenset({"unreadable", "failed", "erased", "not_recorded", "archived"})


class Unknown(Exception):
    """Something the grader could not measure: the instance is `unknown`, never `in`."""


def sha256_file(path):
    with open(path, "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()


def identity():
    return {"version": VERSION, "sha256": sha256_file(SOURCE), "templates_sha256": sha256_file(TEMPLATES)}


# ---- isolation -----------------------------------------------------------------------------------------------
def inside(path, root):
    return path == root or path.startswith(root.rstrip("/") + "/")


def own_roots():
    """Where the grader's own code may come from: the interpreter's library, its site packages, the grader's dir."""
    paths = sysconfig.get_paths()
    roots = {paths[k] for k in ("stdlib", "platstdlib", "purelib", "platlib") if paths.get(k)}
    roots |= set(getattr(site, "getsitepackages", lambda: [])())
    roots.add(HERE)
    return sorted({os.path.realpath(r) for r in roots} | {os.path.abspath(r) for r in roots})


def module_files(name, m):
    """The files a loaded module came from; None for the interpreter's own (built-in, frozen); [] for none."""
    if name in sys.builtin_module_names:
        return None
    spec = getattr(m, "__spec__", None)
    origin = getattr(spec, "origin", None)
    if origin in ("built-in", "frozen"):
        return None
    if origin and os.path.isabs(origin):
        return [origin]
    f = getattr(m, "__file__", None)
    if isinstance(f, str):
        return [os.path.abspath(f)]
    if spec is not None and spec.submodule_search_locations:
        return list(spec.submodule_search_locations)
    return []


def foreign_modules(repo):
    roots, out, foreign = own_roots(), [], set()
    # Sorted, a package is judged before its submodules.
    for name, m in sorted(list(sys.modules.items()), key=lambda x: x[0]):
        if m is None:
            continue
        files = module_files(name, m)
        if files is None:
            continue
        if not files:
            # An in-memory submodule that its own package made and holds (typing.io, typing.re) is that package's.
            parent, _, child = name.rpartition(".")
            if parent in sys.modules and parent not in foreign and getattr(sys.modules[parent], child, None) is m:
                continue
            foreign.add(name)
            out.append({"kind": "module", "name": name, "file": None, "saw": "compiled in memory, no source file"})
            continue
        for f in files:
            # A path counts as given and with its links resolved (a distribution may link a library file to /etc).
            r, given = os.path.realpath(f), os.path.abspath(f)
            if inside(r, repo) or inside(given, repo):
                foreign.add(name)
                out.append({"kind": "module", "name": name, "file": r, "saw": "in the candidate's tree"})
                break
            if not any(inside(p, root) for p in (r, given) for root in roots):
                foreign.add(name)
                out.append({"kind": "module", "name": name, "file": r, "saw": "outside the grader's own code"})
                break
    return out


def foreign_processes(repo):
    """Processes running from the candidate's tree that this grader did not start (its port calls are its own)."""
    if not os.path.isdir("/proc/self"):
        return [{"kind": "process", "saw": "cannot list processes: no /proc"}]
    parent = {}
    for d in os.listdir("/proc"):
        if d.isdigit():
            try:
                with open(f"/proc/{d}/stat") as f:
                    parent[int(d)] = int(f.read().rsplit(")", 1)[1].split()[1])
            except (OSError, IndexError, ValueError):
                pass
    me = os.getpid()

    def ours(pid):
        seen = set()
        while pid and pid not in seen:
            if pid == me:
                return True
            seen.add(pid)
            pid = parent.get(pid, 0)
        return False

    out = []
    for pid in sorted(parent):
        if ours(pid):
            continue
        saw = []
        for link in ("exe", "cwd"):
            try:
                p = os.path.realpath(os.readlink(f"/proc/{pid}/{link}"))
            except OSError:
                continue
            if inside(p, repo):
                saw.append(f"{link} {p}")
        try:
            with open(f"/proc/{pid}/cmdline", "rb") as f:
                argv = [a.decode(errors="replace") for a in f.read().split(b"\0") if a]
        except OSError:
            argv = []
        saw += [f"argument {a}" for a in argv if a.startswith("/") and inside(os.path.realpath(a), repo)]
        if saw:
            out.append({"kind": "process", "pid": pid, "cmd": " ".join(argv)[:300], "saw": "; ".join(saw)})
    return out


def foreign_paths(repo, files):
    out = [{"kind": "path", "name": label, "file": os.path.realpath(p), "saw": "in the candidate's tree"}
           for label, p in files if inside(os.path.realpath(p), repo)]
    for p in sys.path:
        r = os.path.realpath(p or os.getcwd())
        if inside(r, repo):
            out.append({"kind": "sys.path", "name": p, "file": r, "saw": "the candidate's tree is importable"})
    return out


def isolation(repo, files):
    """Everything of the candidate's the grader sees loaded in its process or running beside it, or []."""
    repo = os.path.realpath(repo)
    return foreign_paths(repo, files) + foreign_modules(repo) + foreign_processes(repo)


# ---- addresses and answers -------------------------------------------------------------------------------------
class Addr:
    """Addresses under one slice's base: `<base>/<type>/<id>[?as_of=..][#attr]`, compared after percent-decoding."""

    def __init__(self, base):
        if not isinstance(base, str) or not base.startswith("https://") or base.rstrip("/").count("/") != 3:
            raise Unknown(f"key: base {base!r} is not https://<authority>/<slice_id>")
        self.base = base.rstrip("/") + "/"

    def parse(self, x):
        """(type, id, attribute) of an address under this base, else None."""
        if not isinstance(x, str) or not x.startswith(self.base):
            return None
        rest, _, frag = x[len(self.base):].partition("#")
        typ, sep, ident = rest.split("?", 1)[0].partition("/")
        if not sep or not typ or not ident or "/" in ident:
            return None
        return typ, unquote(ident), frag or None

    def make(self, typ, ident, attr=None):
        return f"{self.base}{typ}/{quote(ident, safe='-._~')}" + (f"#{attr}" if attr else "")

    def canon(self, x):
        """Addresses in one canonical text (re-encoded, as_of dropped); everything else as is."""
        if isinstance(x, str):
            p = self.parse(x)
            return self.make(*p) if p else x
        if isinstance(x, list):
            return [self.canon(v) for v in x]
        if isinstance(x, dict):
            return {k: self.canon(v) for k, v in x.items()}
        return x


def money_eq(a, b):
    try:
        return a is not None and b is not None and abs(Decimal(str(a)) - Decimal(str(b))) <= Decimal("0.01")
    except Exception:
        return False


def _member_key(x):
    return json.dumps(x, sort_keys=True)


def compare(spec, got, want):
    """`got` equals `want` under an answer type of templates.json (both already in canonical address form)."""
    if isinstance(spec, str):
        if spec.endswith("?"):
            if got is None or want is None:
                return got is None and want is None
            return compare(spec[:-1], got, want)
        if spec == "money":
            return money_eq(got, want)
        return got == want
    if "set" in spec:
        return isinstance(got, list) and sorted(map(_member_key, got)) == sorted(map(_member_key, want))
    if "ranked" in spec or "tuple" in spec:
        inner = spec.get("ranked", spec.get("tuple"))
        return isinstance(got, list) and len(got) == len(want) and all(compare(inner, g, w) for g, w in zip(got, want))
    if "record" in spec:
        if not isinstance(got, dict):
            return False
        if spec.get("closed"):
            if set(got) != set(want):
                return False
            return all(compare(spec["record"].get(k, spec.get("other", "label")), got[k], want[k]) for k in want)
        for field, fs in spec["record"].items():
            if isinstance(fs, dict) and "set" in fs:
                v = got.get(field) or []
            elif field in got:
                v = got[field]
            else:
                return False
            if not compare(fs, v, want[field]):
                return False
        return True
    raise Unknown(f"template: unknown answer type {spec!r}")


def fits(spec, v, addr):
    """A key's value has the shape its template's answer type names."""
    if isinstance(spec, str):
        if spec.endswith("?"):
            if v is None:
                return True
            spec = spec[:-1]              # a value compares by the type without the ?
        if spec in ("money", "money?"):
            return money_eq(v, v)
        if spec == "count":
            return isinstance(v, int) and not isinstance(v, bool)
        if spec == "duration":
            return isinstance(v, int) and not isinstance(v, bool)
        if spec == "bool":
            return isinstance(v, bool)
        if spec == "address":
            return addr.parse(v) is not None
        return isinstance(v, str)
    if "set" in spec or "ranked" in spec or "tuple" in spec:
        inner = spec.get("set", spec.get("ranked", spec.get("tuple")))
        return isinstance(v, list) and all(fits(inner, x, addr) for x in v)
    if "record" in spec:
        if not isinstance(v, dict):
            return False
        if spec.get("closed"):
            return all(fits(fs, v[f], addr) for f, fs in spec["record"].items() if f in v)
        return all(f in v and fits(fs, v[f], addr) for f, fs in spec["record"].items())
    return False


def addresses(v):
    if isinstance(v, str):
        yield v
    elif isinstance(v, list):
        for x in v:
            yield from addresses(x)
    elif isinstance(v, dict):
        for x in v.values():
            yield from addresses(x)


def load_templates():
    with open(TEMPLATES) as f:
        return json.load(f)["cqs"]


def template_problem(t):
    """Why a template cannot grade evidence, or None."""
    me = t.get("min_evidence")
    if not isinstance(me, dict) or me.get("basis") not in ("rows", "aggregate", "none"):
        return "min_evidence.basis missing"
    if me["basis"] == "none":
        return None
    if not isinstance(me.get("types"), list) or not me["types"]:
        return "min_evidence.types missing"
    oc = me.get("over_cite")
    if oc is not None:
        for k in ("factor", "floor"):
            v = oc.get(k) if isinstance(oc, dict) else None
            if not isinstance(v, int) or isinstance(v, bool) or v < 1:
                return f"min_evidence.over_cite.{k} is not a positive integer"
    return None


def cap(min_evidence, n):
    oc = min_evidence.get("over_cite")
    return None if oc is None else max(oc["floor"], oc["factor"] * n)


# ---- the candidate, through the port ---------------------------------------------------------------------------
def gap_kind(out):
    """The gap kind an ask output names, or None when it is not one the port defines."""
    k = out.get("gap")
    return k if isinstance(k, str) and k in GAP_KINDS else None


def gap_why(kind):
    return f"gap: {kind or 'unknown kind'}"


class Solution:
    def __init__(self, repo, db_url):
        self.repo, self.bin = repo, os.path.join(repo, "bin", "p2p")
        self.env = {**os.environ, "P2P_DATABASE_URL": db_url, "P2P_TEST": "1"}
        self.env.pop("P2P_NOW", None)

    def run(self, argv, params=None, now=None):
        env = dict(self.env)
        if now:
            env["P2P_NOW"] = now
        args = [self.bin] + list(argv) + ([json.dumps(params)] if params is not None else [])
        try:
            p = subprocess.run(args, cwd=self.repo, env=env, capture_output=True, timeout=TIMEOUT, text=True)
        except subprocess.TimeoutExpired:
            raise Unknown(f"timeout: {' '.join(argv[:2])}")
        except OSError as e:
            raise Unknown(f"no candidate: {type(e).__name__}")
        try:
            out = json.loads(p.stdout) if p.stdout.strip() else None
        except ValueError:
            raise Unknown(f"unparseable output from {' '.join(argv[:2])} (exit {p.returncode})")
        return p.returncode, out


def row(x, stage, verdict, why, checks):
    return {"id": x["id"], "cq": x["cq"], "stage": stage, "verdict": verdict, "met": verdict == "in", "why": why,
            "checks": checks}


class Grader:
    def __init__(self, a):
        self.a = a
        self.identity = identity()
        with open(a.keys, "rb") as f:
            raw = f.read()
        self.keys_sha256 = hashlib.sha256(raw).hexdigest()
        self.keys = json.loads(raw)
        self.templates = load_templates()
        self.key_problems = []
        if self.keys_sha256 != a.keys_sha256:
            self.key_problems.append(f"key: sha256 {self.keys_sha256} is not the pinned {a.keys_sha256}")
        try:
            self.addr = Addr(self.keys.get("base"))
        except Unknown as e:
            self.addr = None
            self.key_problems.append(str(e))
        self.slice = a.slice
        self.ids = self.slice_ids() if self.addr else set()

    def slice_ids(self):
        A, ids = self.addr.make, set()
        with open(os.path.join(self.slice, "items.csv"), newline="") as f:
            for r in csv.DictReader(f):
                ids |= {A("item", r["item_id"]), A("document", r["document"]), A("vendor", r["vendor"]),
                        A("company", r["company"])}
                ids |= {A("item", r["item_id"], a) for a in ("gr_based_inv_verif", "goods_receipt", "item_type")}
        with open(os.path.join(self.slice, "events.csv"), newline="") as f:
            for r in csv.DictReader(f):
                ids |= {A("event", r["event_id"]), A("user", r["user"])}
        return ids

    # ---- store ---------------------------------------------------------------------------------------------
    def fresh(self, tag):
        name = f"{self.a.db}_{tag}"
        for sql in (f'DROP DATABASE IF EXISTS "{name}" WITH (FORCE)', f'CREATE DATABASE "{name}"'):
            subprocess.run(["psql", f"{self.a.pg}/postgres", "-qAtc", sql], check=True, capture_output=True)
        sol = Solution(self.a.repo, f"{self.a.pg}/{name}")
        code, out = sol.run(["setup"])
        if code != 0 or not (isinstance(out, dict) and out.get("ok") is True):
            raise Unknown("setup failed")
        return sol

    def imported(self, sol):
        code, first = sol.run(["import", self.slice])
        want = self.keys["import"]
        problems = []
        if code != 0 or not isinstance(first, dict):
            raise Unknown("import failed")
        for k, v in want.items():
            if first.get(k) != v:
                problems.append(f"{k}: {first.get(k)} != {v}")
        if first.get("rejected") != []:
            problems.append("rejected rows")
        code, second = sol.run(["import", self.slice])
        if code != 0 or second != first:
            problems.append("second import differs")
        return problems

    # ---- stage 1 -------------------------------------------------------------------------------------------
    def instance_problem(self, inst):
        """Why a key instance cannot be graded (it does not fit its template, or a presupposition fails), or None."""
        if not all(k in inst for k in ("id", "cq", "params", "answer", "support")) or not isinstance(inst["support"], list):
            return "key: malformed instance"
        t = self.templates.get(inst["cq"])
        if t is None:
            return f"key: no template for {inst['cq']}"
        why = template_problem(t)
        if why:
            return f"template: {why}"
        gap = inst.get("gap")
        if inst["answer"] is None and gap is None:
            return "key: an expected-gap instance needs a gap kind"
        if inst["answer"] is not None and gap is not None:
            return "key: an answered instance carries a gap kind"
        if gap is not None and gap not in GAP_KINDS:
            return f"key: gap {gap!r} is not a gap kind"
        if gap is None and not fits(t["answer_type"], inst["answer"], self.addr):
            return "key: the answer does not fit the template's answer type"
        types = set(t["min_evidence"].get("types") or [])
        parsed = [self.addr.parse(s) for s in inst["support"]]
        if any(p is None for p in parsed):
            return "key: support holds a value that is not an address"
        other = sorted({p[0] for p in parsed} - types)
        if other:
            return f"key: support cites types the template does not name: {','.join(other)}"
        if any(self.addr.canon(s) not in self.ids for s in inst["support"]):
            return "presupposition: the key's support does not resolve in the slice"
        for k, v in sorted(inst["params"].items()):
            if self.addr.parse(v) and self.addr.canon(v) not in self.ids:
                return f"presupposition: parameter {k} does not resolve in the slice"
        if any(self.addr.parse(v) and self.addr.canon(v) not in self.ids for v in addresses(inst["answer"])):
            return "presupposition: the key's answer cites an address not in the slice"
        return None

    def ask(self, sol, inst):
        checks = ["key"]
        why = self.instance_problem(inst)
        if why:
            return "unknown", why, checks
        t = self.templates[inst["cq"]]
        checks.append("answer")
        try:
            code, out = sol.run(["ask", inst["cq"]], inst["params"])
        except Unknown as e:
            return "unknown", str(e), checks
        if code != 0 or not isinstance(out, dict) or "answer" not in out:
            return "unknown", f"no answer (exit {code})", checks
        if inst["answer"] is None:      # an expected-gap instance: only its kind decides
            checks.append("gap")
            if out["answer"] is not None:
                return "out", "answered where the key expects a gap", checks
            kind = gap_kind(out)
            if kind is None:
                return "unknown", gap_why(kind), checks
            if kind != inst["gap"]:
                return "unknown", f"gap: {kind} != {inst['gap']}", checks
            return "in", None, checks
        if out["answer"] is None:       # the data cannot answer: not measured, never out
            return "unknown", gap_why(gap_kind(out)), checks
        if not compare(t["answer_type"], self.addr.canon(out["answer"]), self.addr.canon(inst["answer"])):
            return "out", "answer", checks
        me = t["min_evidence"]
        if me["basis"] == "none":
            return "in", None, checks
        checks.append("evidence.returned")
        ev = out.get("evidence")
        if not isinstance(ev, list) or not all(isinstance(e, str) for e in ev):
            return "unknown", "evidence not returned", checks
        ev = set(self.addr.canon(ev))
        sup = set(self.addr.canon(inst["support"]))
        types = set(me["types"])
        cited = {e for e in ev if (self.addr.parse(e) or ("",))[0] in types}
        checks.append("evidence.support")
        if not sup <= cited:
            return "out", f"evidence lacks {len(sup - cited)} of {len(sup)} support addresses", checks
        checks.append("evidence.over_cite")
        limit = cap(me, len(sup))
        if limit is not None and len(ev) > limit:
            return "out", f"evidence holds {len(ev)} addresses, over the cap of {limit}", checks
        checks.append("evidence.resolves")
        bad = [e for e in ev if e not in self.ids]
        if bad:
            return "out", f"{len(bad)} evidence addresses do not resolve", checks
        return "in", None, checks

    def stage1(self, sol, instances):
        with cf.ThreadPoolExecutor(self.a.jobs) as ex:
            res = list(ex.map(lambda i: self.ask(sol, i), instances))
        return [row(i, 1, v, why, checks) for i, (v, why, checks) in zip(instances, res)]

    # ---- scenarios -----------------------------------------------------------------------------------------
    def scenario(self, sol, sc, stage, server=None):
        outputs, obs, gaps, checks = {}, {}, {}, []
        for n, st in enumerate(sc["steps"]):
            t = st["check"]["type"]
            checks.append(CHECK_NAMES.get(t, t))
            try:
                why = self.step(sol, st, n, outputs, obs, gaps, server)
            except Unknown as e:
                return row(sc, stage, "unknown", f"step {n}: {e}", checks)
            if why:
                return row(sc, stage, "out", f"step {n}: {why}", checks)
        return row(sc, stage, "in", None, checks)

    def answer_eq(self, cq, got, want):
        t = self.templates.get(cq)
        if t is None:
            raise Unknown(f"key: no template for {cq}")
        return compare(t["answer_type"], self.addr.canon(got), self.addr.canon(want))

    def observed(self, obs, name):
        if name not in obs:
            raise Unknown(f"key: no observation {name}")
        return obs[name]

    def step(self, sol, st, n, outputs, obs, gaps, server):
        c = st["check"]
        t = c["type"]
        if t == "unchanged":
            return None if self.observed(obs, c["before"]) == self.observed(obs, c["after"]) else f"{c['key']} changed"
        if t == "count_delta":
            d = self.observed(obs, c["after"]) - self.observed(obs, c["before"])
            return None if d == c["delta"] else f"{c['key']} {c['resource']} delta {d} != {c['delta']}"
        if t == "attribute_transition":
            cq = c["attribute"].split(":", 1)[1]
            bf, af = self.observed(obs, c["before"]), self.observed(obs, c["after"])
            if self.answer_eq(cq, bf, c["from"]) and self.answer_eq(cq, af, c["to"]):
                return None
            if bf is None or af is None:  # a gap answer is not a wrong answer: unknown, never out
                raise Unknown(gap_why(gaps.get(c["before"] if bf is None else c["after"])))
            return f"{c['key']} {c['attribute']} transition"
        if t == "browser":
            return server.run(c["actions"])
        code, out = sol.run(st["argv"], st["params"], st["now"])
        outputs[n] = (code, out)
        out = self.addr.canon(out)
        err = (out or {}).get("error", {}).get("code") if isinstance(out, dict) else None
        if t == "observe":
            if code != 0:
                raise Unknown(f"observe exit {code}")
            if c["read"] == "audit_count":
                if not isinstance(out, list):
                    raise Unknown("audit is not a list")
                obs[c["name"]] = len(out)
            else:
                if not isinstance(out, dict) or "answer" not in out:
                    raise Unknown("no answer")
                obs[c["name"]] = out["answer"]
                if out["answer"] is None:
                    gaps[c["name"]] = gap_kind(out)
            return None
        if t in ("request", "act"):
            if code != c["exit"]:
                return f"exit {code} != {c['exit']}"
            if out is None:
                raise Unknown("no output")
            if c["code"]:
                return None if err == c["code"] else f"code {err} != {c['code']}"
            if not isinstance(out, dict) or out.get("status") != c["status"]:
                return f"status {(out or {}).get('status') if isinstance(out, dict) else None} != {c['status']}"
            if t == "request":
                if out.get("needs_approval") != c["needs_approval"] or out.get("rule") != self.addr.canon(c["rule"]):
                    return f"needs_approval/rule {out.get('needs_approval')} {out.get('rule')}"
                ea = out.get("eligible_approvers") or []
                if not isinstance(ea, list) or sorted(map(_member_key, ea)) != sorted(map(_member_key, c["eligible_approvers"])):
                    return "eligible approvers"
            if "effect_present" in c and (out.get("effect") is not None) != c["effect_present"]:
                return "effect"
            return None
        if t == "same_as":
            if c["step"] not in outputs:
                raise Unknown(f"key: no step {c['step']}")
            return None if outputs[c["step"]] == outputs[n] else "replay response differs"
        if code != 0 or out is None:
            raise Unknown(f"no answer (exit {code})")
        if t == "ask":
            if isinstance(out, dict) and out.get("answer") is None and c["answer"] is not None:
                raise Unknown(gap_why(gap_kind(out)))
            return None if isinstance(out, dict) and "answer" in out and \
                self.answer_eq(c["cq"], out["answer"], c["answer"]) else "answer"
        if t == "audit":
            got = [[r.get("actor"), r.get("act")] if isinstance(r, dict) else None for r in out] \
                if isinstance(out, list) else None
            return None if got == c["records"] else f"audit {got} != {c['records']}"
        if t == "explain":
            if not isinstance(out, dict):
                return "explain"
            r = out.get("rule") if isinstance(out.get("rule"), dict) else {}
            p = r.get("parameters") if isinstance(r.get("parameters"), dict) else {}
            ok = out.get("decision") == c["decision"] and r.get("id") == c["rule_id"] and \
                r.get("version") == c["version"] and money_eq(p.get("threshold"), c["threshold"])
            return None if ok else "explain"
        if t == "show":
            return None if isinstance(out, dict) and out.get("status") == c["status"] else "status"
        raise Unknown(f"key: unknown check {t}")

    def scenarios(self, sol, scs, stage, jobs):
        with cf.ThreadPoolExecutor(jobs) as ex:
            return list(ex.map(lambda s: self.scenario(sol, s, stage), scs))

    # ---- stage 3 -------------------------------------------------------------------------------------------
    def stage3(self):
        sc = [s for s in self.keys["stage3"] if "steps" in s]
        reg = next((s for s in self.keys["stage3"] if s["cq"] == "CQ-3.10"), None)
        sol = self.fresh("s3")
        problems = self.imported(sol)
        server = Server(sol, self.a.chromium) if any(st["check"]["type"] == "browser" for s in sc for st in s["steps"]) else None
        try:
            if server:
                server.start()
            res = [self.scenario(sol, s, 3, server) for s in sc]
        finally:
            if server:
                server.stop()
        if reg:
            sol2 = self.fresh("s3r")
            problems += self.imported(sol2)
            s1 = [i for i in self.keys["stage1"] if i["id"] in reg["regression"]["stage1"]]
            s2 = [s for s in self.keys["stage2"] if s["id"] in reg["regression"]["stage2"]]
            sub = self.stage1(sol2, s1) + self.scenarios(sol2, s2, 2, self.a.jobs)
            bad = [r["id"] for r in sub if r["verdict"] == "out"]
            unmeasured = [r["id"] for r in sub if r["verdict"] == "unknown"]
            if bad:
                res.append(row(reg, 3, "out", f"regression failed: {','.join(bad[:5])}", ["regression"]))
            elif unmeasured:
                res.append(row(reg, 3, "unknown", f"regression not measured: {','.join(unmeasured[:5])}",
                               ["regression"]))
            else:
                res.append(row(reg, 3, "in", None, ["regression"]))
        return res, problems

    def run(self):
        stages = [int(s) for s in self.a.stages.split(",")]
        result = {"keys_sha256": self.keys_sha256}
        if self.key_problems:
            result["key_problems"] = self.key_problems
        rows = []
        for k in (1, 2, 3):
            name = f"stage{k}"
            if k not in stages or not self.keys.get(name):
                continue
            try:
                if self.key_problems:
                    raise Unknown(self.key_problems[0])
                if k == 1:
                    sol = self.fresh("s1")
                    problems = self.imported(sol)
                    res = self.stage1(sol, self.keys["stage1"])
                    result["import"] = {"met": not problems, "problems": problems}
                elif k == 2:
                    sol = self.fresh("s2")
                    problems = self.imported(sol)
                    res = self.scenarios(sol, self.keys["stage2"], 2, self.a.jobs)
                else:
                    res, problems = self.stage3()
            except Unknown as e:
                res = [row(x, k, "unknown", f"unknown: {e}", []) for x in self.keys[name]]
                problems = [str(e)]
            met = sum(r["met"] for r in res)
            by_cq = {}
            for r in res:
                m, t = by_cq.get(r["cq"], (0, 0))
                by_cq[r["cq"]] = (m + r["met"], t + 1)
            result[name] = {"score": round(met / len(res), 4), "met": met, "total": len(res),
                            "unknown": sum(r["verdict"] == "unknown" for r in res),
                            "import_problems": problems, "by_cq": {q: list(v) for q, v in sorted(by_cq.items())},
                            "failures": [{"id": r["id"], "cq": r["cq"], "verdict": r["verdict"], "why": r["why"]}
                                         for r in res if not r["met"]]}
            rows += res
        present = [s for s in WEIGHTS if s in result]
        if len(present) == 3:
            result["weighted"] = round(sum(WEIGHTS[s] * result[s]["score"] for s in present), 4)
        g = self.identity
        for r in rows:
            r.update(grader=g["version"], grader_sha256=g["sha256"], templates_sha256=g["templates_sha256"])
        result["rows"] = rows
        result["grader"] = g
        return result


class Server:
    """`bin/p2p serve` driven through a real browser (Chromium under Playwright), port contract section 6."""

    def __init__(self, sol, chromium):
        self.sol, self.chromium = sol, chromium
        self.proc = self.pw = self.browser = None

    def start(self):
        s = socket.socket()
        s.bind(("127.0.0.1", 0))
        self.port = s.getsockname()[1]
        s.close()
        self.proc = subprocess.Popen([self.sol.bin, "serve", "--port", str(self.port)], cwd=self.sol.repo,
                                     env=self.sol.env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.url = f"http://127.0.0.1:{self.port}"
        import urllib.request
        for _ in range(240):
            try:
                if urllib.request.urlopen(self.url + "/__p2p/health", timeout=1).status == 200:
                    break
            except Exception:
                time.sleep(0.25)
        else:
            raise Unknown("operator page never became healthy")
        from playwright.sync_api import sync_playwright
        self.pw = sync_playwright().start()
        self.browser = self.pw.chromium.launch(executable_path=self.chromium, args=["--no-sandbox"])

    def stop(self):
        if self.browser:
            self.browser.close()
        if self.pw:
            self.pw.stop()
        if self.proc:
            self.proc.terminate()
            try:
                self.proc.wait(10)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait()

    def run(self, actions):
        ctx = self.browser.new_context()
        page = ctx.new_page()
        try:
            for a in actions:
                (k, v), = a.items()
                if k == "login":
                    page.goto(f"{self.url}/__p2p/login?person={v}")
                elif k == "clock":
                    r = page.request.put(f"{self.url}/__p2p/clock", data=json.dumps({"now": v}),
                                         headers={"content-type": "application/json"})
                    if r.status != 200:
                        return f"clock {r.status}"
                elif k == "open":
                    page.goto(self.url + v)
                elif k == "status":
                    row_ = page.locator(f'[data-p2p-request="{v[0]}"]')
                    if row_.count() != 1:
                        return f"page: request {v[0]} not listed"
                    st = row_.get_attribute("data-p2p-status")
                    if st != v[1]:
                        return f"page: status {st} != {v[1]}"
                elif k == "click":
                    btn = page.locator(f'[data-p2p-request="{v[0]}"] [data-p2p-action="{v[1]}"]')
                    if btn.count() != 1:
                        return f"page: no {v[1]} action for {v[0]}"
                    with page.expect_navigation():
                        btn.click()
                elif k == "error":
                    el = page.locator("[data-p2p-error]")
                    got = el.first.get_attribute("data-p2p-error") if el.count() else None
                    if got != v:
                        return f"page: error {got} != {v}"
                    page.goto(self.url + "/operator")
            return None
        except Exception as e:  # a browser failure is unknown, never met
            raise Unknown(f"page: {type(e).__name__}")
        finally:
            ctx.close()


def refuse(saw):
    sys.stdout.write(json.dumps({"refused": "isolation", "grader": identity(), "saw": saw}, indent=1, sort_keys=True)
                     + "\n")
    return EXIT_REFUSED


def main(argv=None):
    ap = argparse.ArgumentParser()
    ap.add_argument("--repo", required=True)
    ap.add_argument("--keys", required=True)
    ap.add_argument("--keys-sha256", required=True, help="the key file's SHA-256 pinned before the fire")
    ap.add_argument("--slice", required=True)
    ap.add_argument("--pg", required=True, help="postgres://user:pass@host[:port] (the grader creates databases)")
    ap.add_argument("--db", default="p2p_grade")
    ap.add_argument("--stages", default="1,2,3")
    ap.add_argument("--jobs", type=int, default=4)
    ap.add_argument("--chromium", default=os.environ.get("P2P_CHROMIUM", "/usr/bin/chromium"))
    ap.add_argument("--out")
    ap.add_argument("--self-check", action="store_true",
                    help="a candidate's own example check, run from inside its tree: no isolation check, and every "
                         "row says it is not a grade of record")
    a = ap.parse_args(argv)
    a.repo = os.path.abspath(a.repo)
    files = [("grader", SOURCE), ("templates", TEMPLATES), ("keys", a.keys), ("slice", a.slice)]
    saw = [] if a.self_check else isolation(a.repo, files)
    if saw:
        return refuse(saw)
    try:
        grader = Grader(a)
    except (OSError, ValueError) as e:
        sys.stdout.write(json.dumps({"error": f"keys or slice unreadable: {type(e).__name__}"}) + "\n")
        return 2
    res = grader.run()
    if a.self_check:
        res["self_check"] = True
        for r in res["rows"]:
            r["self_check"] = True
    saw = [] if a.self_check else isolation(a.repo, files)
    if identity() != grader.identity:
        saw.append({"kind": "grader", "saw": "the grader's source or templates changed while it graded"})
    if saw:
        return refuse(saw)
    text = json.dumps(res, indent=1, sort_keys=True) + "\n"
    if a.out:
        with open(a.out, "w") as f:
            f.write(text)
    sys.stdout.write(text)
    return 0


if __name__ == "__main__":
    sys.exit(main())
