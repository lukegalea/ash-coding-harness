#!/usr/bin/env python3
"""Negative controls for the grader's tests: each variant breaks one guarantee of grade.py on purpose, and the test
suite must fail on every one of them. Exit 0 only if every variant is caught.

    python3 test/broken.py        (from the grader's directory)
"""
import os, re, shutil, subprocess, sys, tempfile

GRADER_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# name -> (guarantee, old text, new text): each old text must occur in grade.py exactly once.
VARIANTS = {
    "unknown-counts-as-met": ("unknown never in", '"met": verdict == "in"', '"met": verdict != "out"'),
    "no-answer-is-out": ("unknown never in", 'return "unknown", f"no answer (exit {code})", checks',
                         'return "out", f"no answer (exit {code})", checks'),
    "gap-grades-out": ("unknown never in", 'return "unknown", gap_why(gap_kind(out)), checks',
                       'return "out", gap_why(gap_kind(out)), checks'),
    "gap-kind-matches-anything": ("unknown never in", 'if kind != inst["gap"]:', "if False:"),
    "answered-gap-in": ("unknown never in", 'return "out", "answered where the key expects a gap", checks',
                        'return "in", None, checks'),
    "gap-key-unvalidated": ("unknown never in", 'if inst["answer"] is None and gap is None:', "if False:"),
    "gap-kind-unvalidated": ("unknown never in", 'if gap is not None and gap not in GAP_KINDS:', "if False:"),
    "nullable-member-is-key-problem": ("unknown never in",
                                       '            spec = spec[:-1]              # a value compares by the type without the ?',
                                       '            pass'),
    "scenario-gap-is-out": ("unknown never in",
                            'raise Unknown(gap_why(gaps.get(c["before"] if bf is None else c["after"])))', "pass"),
    "missing-evidence-passes": ("unknown never in", 'return "unknown", "evidence not returned", checks',
                                'return "in", None, checks'),
    "key-pin-ignored": ("unknown never in", "if self.keys_sha256 != a.keys_sha256:", "if False:"),
    "key-template-fit-unchecked": ("unknown never in", "        other = sorted({p[0] for p in parsed} - types)",
                                   "        other = []"),
    "presupposition-unchecked": ("unknown never in",
                                 'if any(self.addr.canon(s) not in self.ids for s in inst["support"]):', "if False:"),
    "evidence-uncapped": ("unknown never in", "if limit is not None and len(ev) > limit:", "if False:"),
    "isolation-off": ("isolation", '    repo = os.path.realpath(repo)\n    return foreign_paths(',
                      '    return []\n    return foreign_paths('),
    "processes-unchecked": ("isolation", '    if not os.path.isdir("/proc/self"):',
                            '    return []\n    if not os.path.isdir("/proc/self"):'),
    "modules-unchecked": ("isolation", "    roots, out, foreign = own_roots(), [], set()\n", "    return []\n"),
    "timestamp-in-rows": ("determinism", '            "checks": checks}', '            "checks": checks, "at": time.time()}'),
    "rows-in-hash-order": ("determinism", "            rows += res", "            rows += sorted(res, key=lambda r: hash(r['id']))"),
    "no-digest-on-rows": ("determinism",
                          '            r.update(grader=g["version"], grader_sha256=g["sha256"], templates_sha256=g["templates_sha256"])',
                          "            pass"),
}


def main():
    src = open(os.path.join(GRADER_DIR, "grade.py")).read()
    undetected = []
    for name, (guarantee, old, new) in VARIANTS.items():
        assert src.count(old) == 1, (name, src.count(old))
        d = tempfile.mkdtemp(prefix=f"grader-{name}-")
        try:
            shutil.copy(os.path.join(GRADER_DIR, "templates.json"), d)
            shutil.copytree(os.path.join(GRADER_DIR, "test"), os.path.join(d, "test"),
                            ignore=shutil.ignore_patterns("__pycache__", "broken.py"))
            with open(os.path.join(d, "grade.py"), "w") as f:
                f.write(src.replace(old, new))
            p = subprocess.run([sys.executable, "-m", "unittest", "discover", "-s", "test"], cwd=d,
                               capture_output=True, text=True, timeout=600)
            failed = sorted(set(re.findall(r"^(?:FAIL|ERROR): (\w+)", p.stderr, re.M)))
            caught = p.returncode != 0 and failed
            print(f"{'CAUGHT' if caught else 'MISSED'} {name} ({guarantee}): {len(failed)} failing: {', '.join(failed)}")
            if not caught:
                undetected.append(name)
        finally:
            shutil.rmtree(d, ignore_errors=True)
    print(f"{len(VARIANTS) - len(undetected)}/{len(VARIANTS)} broken variants caught")
    return 1 if undetected else 0


if __name__ == "__main__":
    sys.exit(main())
