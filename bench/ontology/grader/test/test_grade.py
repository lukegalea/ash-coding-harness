"""The procure-to-pay grader, end to end against a stub candidate that speaks the port (`bin/p2p`).

No Postgres, no Elixir, no keys of any real case set: a fake `psql` on PATH accepts the grader's database calls, the
stub answers from a table, and the slice and keys are built here. The cases follow the competency-question grader's
three guarantees: isolation is checked, not assumed; what was not measured is `unknown`, never `in`; the same inputs
give the same bytes.

    python3 -m unittest discover -s test        (from the grader's directory)
"""
import contextlib, copy, hashlib, io, json, os, shutil, signal, subprocess, sys, tempfile, time, types, unittest

HERE = os.path.dirname(os.path.abspath(__file__))
GRADER_DIR = os.path.dirname(HERE)
sys.path.insert(0, GRADER_DIR)
import grade  # noqa: E402

B = "https://p2p.invalid/s-test"
T = "2030-01-01T00:00:00Z"


def A(typ, ident, attr=None):
    return f"{B}/{typ}/{ident}" + (f"#{attr}" if attr else "")


ITEMS = [("D1_00010", "D1", "V1", "C1"), ("D1_00020", "D1", "V1", "C1"), ("D2_00010", "D2", "V2", "C1")]
EVENTS = [("e1", "D1_00010", "user_001"), ("e2", "D1_00010", "user_001"), ("e3", "D2_00010", "batch_01")]

STAGE1 = [
    {"id": "s1-000", "cq": "CQ-1.01", "mode": "KP", "params": {"document": A("document", "D1")},
     "answer": [A("item", "D1_00010"), A("item", "D1_00020")],
     "support": [A("item", "D1_00010"), A("item", "D1_00020")]},
    {"id": "s1-001", "cq": "CQ-1.03", "mode": "KP", "params": {"item": A("item", "D1_00010"), "as_of": T},
     "answer": 1, "support": [A("event", "e1"), A("event", "e2")]},
    {"id": "s1-002", "cq": "CQ-1.07", "mode": "KP", "params": {"vendor": A("vendor", "V2"), "as_of": T},
     "answer": "10.00", "support": [A("event", "e3")]},
    {"id": "s1-003", "cq": "CQ-1.05", "mode": "KP", "params": {"item": A("item", "D1_00010"), "as_of": T},
     "answer": {"status": "open", "reasons": []}, "support": [A("event", "e2")]},
]


def step(argv, params, check, now="2030-01-02T00:00:00Z"):
    return {"argv": argv, "params": params, "check": check, "now": now if argv else None}


REQ = {"request_id": "req-1", "subject": A("item", "D1_00010"), "amount": "5.00", "as": "person_001"}
STAGE2 = [
    {"id": "203-0", "cq": "CQ-2.03", "steps": [
        step(["audit", "--subject", A("item", "D1_00010")], None,
             {"type": "observe", "name": "o1", "key": "D1_00010", "read": "audit_count"}),
        step(["request", "clear_out_of_tolerance"], REQ,
             {"type": "request", "exit": 0, "code": None, "status": "pending", "needs_approval": True,
              "rule": A("rule", "clear_out_of_tolerance.C1%401"), "eligible_approvers": ["person_002"]}),
        step(["approve", "req-1"], {"as": "person_002"},
             {"type": "act", "exit": 0, "code": None, "status": "approved", "effect_present": True}),
        step(["audit", "--subject", A("item", "D1_00010")], None,
             {"type": "observe", "name": "o2", "key": "D1_00010", "read": "audit_count"}),
        step(None, None, {"type": "count_delta", "key": "D1_00010", "resource": "audit", "before": "o1", "after": "o2",
                          "delta": 2}),
    ]},
    {"id": "204-0", "cq": "CQ-2.04", "steps": [
        step(["ask", "CQ-1.05"], {"item": A("item", "D2_00010"), "as_of": T},
             {"type": "observe", "name": "o1", "key": "D2_00010", "read": "answer:CQ-1.05"}),
        step(["approve", "req-1"], {"as": "person_009"}, {"type": "act", "exit": 3, "code": "not_authorised"}),
        step(["ask", "CQ-1.05"], {"item": A("item", "D2_00010"), "as_of": T},
             {"type": "observe", "name": "o2", "key": "D2_00010", "read": "answer:CQ-1.05"}),
        step(None, None, {"type": "unchanged", "key": "D2_00010", "before": "o1", "after": "o2"}),
    ]},
]


def keyof(argv, params):
    return json.dumps(list(argv)) + json.dumps(params, sort_keys=True)


STUB = r'''#!/usr/bin/env python3
import json, os, sys, time
root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
spec = json.load(open(os.path.join(root, "p2p.json")))
argv = sys.argv[1:]
log = os.path.join(root, "calls.log")
seen = open(log).read().splitlines().count(json.dumps(argv)) if os.path.exists(log) else 0
with open(log, "a") as f:
    f.write(json.dumps(argv) + "\n")
if argv[0] == "serve":
    time.sleep(120)
    sys.exit(0)
if argv[0] in ("setup", "import"):
    key = argv[0]
else:
    params = json.loads(argv[-1]) if argv[-1].startswith("{") else None
    key = json.dumps(argv[:-1] if params is not None else argv) + json.dumps(params, sort_keys=True)
r = spec.get(key, {"exit": 4, "out": {"error": {"code": "unknown_subject", "message": "no such call"}}})
if isinstance(r, list):  # successive answers to the same call: state the candidate keeps
    r = r[min(seen, len(r) - 1)]
if r.get("sleep"):
    time.sleep(r["sleep"])
if "raw" in r:
    sys.stdout.write(r["raw"])
elif r.get("out") is not None:
    sys.stdout.write(json.dumps(r["out"]))
sys.exit(r.get("exit", 0))
'''


def good_responses(keys):
    """What a correct candidate answers to every call the keys make."""
    r = {"setup": {"out": {"ok": True}},
         "import": {"out": {**keys["import"], "rejected": []}}}
    for i in keys["stage1"]:
        out = {"answer": i["answer"], "evidence": i["support"]}
        if i["answer"] is None:
            out["gap"] = i["gap"]
        r[keyof(["ask", i["cq"]], i["params"])] = {"out": out}
    r[keyof(["audit", "--subject", A("item", "D1_00010")], None)] = [
        {"out": []},
        {"out": [{"actor": "person_001", "act": "request"}, {"actor": "person_002", "act": "approve"}]}]
    r[keyof(["request", "clear_out_of_tolerance"], REQ)] = {"out": {
        "request_id": "req-1", "status": "pending", "needs_approval": True,
        "rule": A("rule", "clear_out_of_tolerance.C1%401"), "eligible_approvers": ["person_002"]}}
    r[keyof(["approve", "req-1"], {"as": "person_002"})] = {"out": {"request_id": "req-1", "status": "approved",
                                                                    "effect": A("event", "fx1")}}
    r[keyof(["approve", "req-1"], {"as": "person_009"})] = {"exit": 3, "out": {"error": {"code": "not_authorised",
                                                                                         "message": "no"}}}
    r[keyof(["ask", "CQ-1.05"], {"item": A("item", "D2_00010"), "as_of": T})] = {
        "out": {"answer": {"status": "compliant", "reasons": []}, "evidence": [A("event", "e3")]}}
    return r


class World:
    """A slice, keys, a stub candidate and a fake psql, in temporary directories."""

    def __init__(self, test):
        self.root = tempfile.mkdtemp(prefix="p2p-grade-test-")
        test.addCleanup(shutil.rmtree, self.root, True)
        self.slice = os.path.join(self.root, "slice")
        self.repo = os.path.join(self.root, "candidate")
        self.tools = os.path.join(self.root, "tools")
        for d in (self.slice, os.path.join(self.repo, "bin"), self.tools):
            os.makedirs(d)
        with open(os.path.join(self.slice, "items.csv"), "w") as f:
            f.write("item_id,document,vendor,company\n" + "".join(",".join(x) + "\n" for x in ITEMS))
        with open(os.path.join(self.slice, "events.csv"), "w") as f:
            f.write("event_id,item_id,user\n" + "".join(",".join(x) + "\n" for x in EVENTS))
        self.write(os.path.join(self.repo, "bin", "p2p"), STUB, 0o755)
        self.write(os.path.join(self.tools, "psql"), "#!/bin/sh\nexit 0\n", 0o755)
        self.keys = {"slice_id": "s-test", "base": B, "import": {"documents": 2, "items": 3, "events": 3, "persons": 2},
                     "stage1": copy.deepcopy(STAGE1), "stage2": copy.deepcopy(STAGE2), "stage3": []}
        self.responses = good_responses(self.keys)
        self.keys_path = os.path.join(self.root, "keys.json")
        self.pin = None
        test.addCleanup(os.environ.__setitem__, "PATH", os.environ["PATH"])
        os.environ["PATH"] = self.tools + os.pathsep + os.environ["PATH"]

    @staticmethod
    def write(path, text, mode=None):
        with open(path, "w") as f:
            f.write(text)
        if mode:
            os.chmod(path, mode)

    def save(self):
        text = json.dumps(self.keys, indent=1, sort_keys=True) + "\n"
        self.write(self.keys_path, text)
        self.write(os.path.join(self.repo, "p2p.json"), json.dumps(self.responses))
        if self.pin is None:
            return hashlib.sha256(text.encode()).hexdigest()
        return self.pin

    def argv(self, stages="1,2"):
        return ["--repo", self.repo, "--keys", self.keys_path, "--keys-sha256", self.save(), "--slice", self.slice,
                "--pg", "postgres://x:y@nowhere", "--stages", stages, "--jobs", "2"]

    def grade(self, stages="1,2"):
        """(exit status, parsed stdout) of the grader run in this process."""
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            code = grade.main(self.argv(stages))
        return code, json.loads(buf.getvalue())

    def rows(self, stages="1,2"):
        code, res = self.grade(stages)
        assert code == 0, res
        return {r["id"]: r for r in res["rows"]}

    def calls(self):
        p = os.path.join(self.repo, "calls.log")
        return open(p).read().splitlines() if os.path.exists(p) else []


class Measured(unittest.TestCase):
    def test_a_right_answer_citing_its_support_is_in(self):
        w = World(self)
        code, res = w.grade()
        self.assertEqual(code, 0)
        self.assertEqual({r["id"]: r["verdict"] for r in res["rows"]},
                         {"s1-000": "in", "s1-001": "in", "s1-002": "in", "s1-003": "in", "203-0": "in", "204-0": "in"})
        self.assertEqual((res["stage1"]["score"], res["stage2"]["score"]), (1.0, 1.0))
        self.assertEqual(res["rows"][1]["checks"], ["key", "answer", "evidence.returned", "evidence.support",
                                                    "evidence.over_cite", "evidence.resolves"])
        self.assertEqual(res["rows"][4]["checks"], ["observe", "request", "act", "observe", "state_count_delta"])
        self.assertIn("state_unchanged", res["rows"][5]["checks"])

    def test_a_wrong_answer_is_out_whatever_it_cites(self):
        w = World(self)
        w.responses[keyof(["ask", "CQ-1.03"], STAGE1[1]["params"])]["out"]["answer"] = 2
        w.responses[keyof(["ask", "CQ-1.07"], STAGE1[2]["params"])]["out"]["answer"] = "10.02"
        rows = w.rows()
        self.assertEqual((rows["s1-001"]["verdict"], rows["s1-001"]["why"]), ("out", "answer"))
        self.assertEqual(rows["s1-002"]["verdict"], "out")
        self.assertFalse(rows["s1-001"]["met"])

    def test_money_within_a_cent_and_addresses_after_decoding_are_equal(self):
        w = World(self)
        w.responses[keyof(["ask", "CQ-1.07"], STAGE1[2]["params"])]["out"]["answer"] = "10.01"
        w.responses[keyof(["ask", "CQ-1.01"], STAGE1[0]["params"])]["out"] = {
            "answer": [A("item", "D1%5F00020") + "?as_of=2030-01-01T00:00:00Z", A("item", "D1_00010")],
            "evidence": [A("item", "D1_00010"), A("item", "D1_00020")]}
        rows = w.rows("1")
        self.assertEqual((rows["s1-002"]["verdict"], rows["s1-000"]["verdict"]), ("in", "in"))

    def test_a_member_that_is_not_an_address_is_out(self):
        w = World(self)
        w.responses[keyof(["ask", "CQ-1.01"], STAGE1[0]["params"])]["out"]["answer"] = ["item:D1_00010", "item:D1_00020"]
        self.assertEqual(w.rows("1")["s1-000"]["verdict"], "out")

    def test_a_wrong_act_outcome_or_state_check_is_out(self):
        w = World(self)
        w.responses[keyof(["approve", "req-1"], {"as": "person_009"})] = {
            "out": {"request_id": "req-1", "status": "approved", "effect": None}}
        w.responses[keyof(["ask", "CQ-1.05"], {"item": A("item", "D2_00010"), "as_of": T})] = {"out": {"answer": {
            "status": "compliant", "reasons": []}}}
        rows = w.rows("2")
        self.assertEqual((rows["204-0"]["verdict"], rows["204-0"]["why"]), ("out", "step 1: exit 0 != 3"))


class NeverInUnmeasured(unittest.TestCase):
    """What the grader could not measure is `unknown`, and `unknown` is never `in` and never counts."""

    def assertAllUnknown(self, res, stage):
        rows = [r for r in res["rows"] if r["stage"] == stage]
        self.assertTrue(rows)
        self.assertEqual({r["verdict"] for r in rows}, {"unknown"})
        self.assertFalse(any(r["met"] for r in rows))
        self.assertEqual(res[f"stage{stage}"]["met"], 0)
        self.assertEqual(res[f"stage{stage}"]["unknown"], len(rows))

    def test_no_run_is_unknown(self):
        w = World(self)
        os.remove(os.path.join(w.repo, "bin", "p2p"))
        code, res = w.grade()
        self.assertEqual(code, 0)
        self.assertAllUnknown(res, 1)
        self.assertAllUnknown(res, 2)
        self.assertIn("no candidate", res["rows"][0]["why"])

        w = World(self)
        w.responses["setup"] = {"exit": 1, "out": {"error": {"code": "internal", "message": "boom"}}}
        code, res = w.grade()
        self.assertAllUnknown(res, 1)
        self.assertEqual(res["rows"][0]["why"], "unknown: setup failed")

    def test_no_answer_is_unknown_not_out_and_never_in(self):
        w = World(self)
        w.responses[keyof(["ask", "CQ-1.03"], STAGE1[1]["params"])] = {"exit": 1, "raw": ""}
        w.responses[keyof(["ask", "CQ-1.07"], STAGE1[2]["params"])] = {"out": {"evidence": STAGE1[2]["support"]}}
        rows = w.rows("1")
        self.assertEqual((rows["s1-001"]["verdict"], rows["s1-001"]["why"]), ("unknown", "no answer (exit 1)"))
        self.assertEqual(rows["s1-002"]["verdict"], "unknown")

    def test_an_incomplete_run_is_unknown(self):
        w = World(self)
        w.responses["import"] = {"exit": 1, "raw": "Traceback: half way\n"}
        code, res = w.grade()
        self.assertAllUnknown(res, 1)
        self.assertAllUnknown(res, 2)

        w = World(self)
        self.addCleanup(setattr, grade, "TIMEOUT", grade.TIMEOUT)
        grade.TIMEOUT = 1
        w.responses[keyof(["approve", "req-1"], {"as": "person_002"})]["sleep"] = 5
        w.responses[keyof(["ask", "CQ-1.05"], {"item": A("item", "D2_00010"), "as_of": T})] = {"raw": "{not json"}
        rows = w.rows("2")
        self.assertEqual((rows["203-0"]["verdict"], rows["203-0"]["why"]), ("unknown", "step 2: timeout: approve req-1"))
        self.assertEqual(rows["204-0"]["verdict"], "unknown")
        self.assertIn("unparseable output", rows["204-0"]["why"])

    def test_a_tampered_key_is_unknown_and_the_candidate_is_never_called(self):
        w = World(self)
        w.pin = w.save()
        w.keys["stage1"][1]["answer"] = 7
        code, res = w.grade()
        self.assertAllUnknown(res, 1)
        self.assertAllUnknown(res, 2)
        self.assertIn("is not the pinned", res["key_problems"][0])
        self.assertEqual(w.calls(), [])

    def test_a_key_that_does_not_fit_its_template_is_unknown(self):
        w = World(self)
        s1 = w.keys["stage1"]
        s1[0]["support"] = ["item:D1_00010"]                      # not an address
        s1[1]["support"] = [A("item", "D1_00010")]                # a type CQ-1.03's template does not name
        s1[2]["answer"] = None                                    # a gap with no kind
        s1[3]["cq"] = "CQ-9.99"                                   # no template
        rows = w.rows("1")
        self.assertEqual({k: (r["verdict"], r["why"]) for k, r in rows.items()}, {
            "s1-000": ("unknown", "key: support holds a value that is not an address"),
            "s1-001": ("unknown", "key: support cites types the template does not name: item"),
            "s1-002": ("unknown", "key: an expected-gap instance needs a gap kind"),
            "s1-003": ("unknown", "key: no template for CQ-9.99")})

    def test_a_null_answer_is_unknown_with_its_gap_kind_never_out(self):
        w = World(self)
        w.responses[keyof(["ask", "CQ-1.01"], STAGE1[0]["params"])] = {"out": {"answer": None, "evidence": [],
                                                                               "gap": "vibes"}}
        w.responses[keyof(["ask", "CQ-1.03"], STAGE1[1]["params"])] = {"out": {"answer": None, "evidence": [],
                                                                               "gap": "erased"}}
        w.responses[keyof(["ask", "CQ-1.07"], STAGE1[2]["params"])] = {"out": {"answer": None, "evidence": []}}
        code, res = w.grade("1")
        rows = {r["id"]: r for r in res["rows"]}
        self.assertEqual((rows["s1-001"]["verdict"], rows["s1-001"]["why"], rows["s1-001"]["met"]),
                         ("unknown", "gap: erased", False))
        self.assertEqual({k: rows[k]["why"] for k in ("s1-000", "s1-002")},
                         {"s1-000": "gap: unknown kind", "s1-002": "gap: unknown kind"})
        self.assertEqual({rows[k]["verdict"] for k in ("s1-000", "s1-001", "s1-002")}, {"unknown"})
        self.assertEqual((rows["s1-003"]["verdict"], res["stage1"]["met"], res["stage1"]["unknown"]), ("in", 1, 3))

    def test_an_expected_gap_key_is_in_only_on_the_same_kind(self):
        w = World(self)
        i = {"id": "s1-004", "cq": "CQ-1.03", "mode": "KP",
             "params": {"item": A("item", "D2_00010"), "as_of": T}, "answer": None, "gap": "archived", "support": []}
        w.keys["stage1"].append(i)
        w.responses = good_responses(w.keys)
        rows = w.rows("1")
        self.assertEqual((rows["s1-004"]["verdict"], rows["s1-004"]["why"], rows["s1-004"]["met"], rows["s1-004"]["checks"]),
                         ("in", None, True, ["key", "answer", "gap"]))
        for resp, expect in (({"answer": None, "evidence": [], "gap": "erased"}, ("unknown", "gap: erased != archived")),
                             ({"answer": None, "evidence": []}, ("unknown", "gap: unknown kind")),
                             ({"answer": 1, "evidence": [A("event", "e1"), A("event", "e3")]},
                              ("out", "answered where the key expects a gap"))):
            w.responses[keyof(["ask", i["cq"]], i["params"])] = {"out": resp}
            rows = w.rows("1")
            self.assertEqual((rows["s1-004"]["verdict"], rows["s1-004"]["why"]), expect)
            self.assertFalse(rows["s1-004"]["met"])

    def test_a_nullable_record_member_is_in_on_null_equals_null_and_out_otherwise(self):
        w = World(self)
        i = {"id": "s1-004", "cq": "CQ-1.10", "mode": "KP",
             "params": {"item": A("item", "D2_00010"), "as_of": T},
             "answer": {"removed": False, "by_kind": "none", "before_clear": None},
             "support": [A("event", "e1")]}
        w.keys["stage1"].append(i)
        w.responses = good_responses(w.keys)
        rows = w.rows("1")
        self.assertEqual((rows["s1-004"]["verdict"], rows["s1-004"]["why"], rows["s1-004"]["met"]),
                         ("in", None, True))
        for resp in ({"removed": False, "by_kind": "none", "before_clear": False},
                     {"removed": False, "by_kind": None, "before_clear": None},
                     {"removed": False, "by_kind": "human", "before_clear": None}):
            w.responses[keyof(["ask", i["cq"]], i["params"])] = {"out": {"answer": resp, "evidence": i["support"]}}
            rows = w.rows("1")
            self.assertEqual((rows["s1-004"]["verdict"], rows["s1-004"]["why"]), ("out", "answer"))
            self.assertFalse(rows["s1-004"]["met"])

    def test_a_null_member_without_a_nullable_type_is_still_a_key_problem(self):
        w = World(self)
        w.keys["stage1"][3]["answer"] = {"status": None, "reasons": []}   # CQ-1.05's status is not nullable
        rows = w.rows("1")
        self.assertEqual((rows["s1-003"]["verdict"], rows["s1-003"]["why"]),
                         ("unknown", "key: the answer does not fit the template's answer type"))

    def test_a_nullable_member_holding_a_value_fits_its_base_type(self):
        w = World(self)
        w.keys["stage1"].append({"id": "s1-005", "cq": "CQ-1.10", "mode": "KP",
                                 "params": {"item": A("item", "D2_00010"), "as_of": T},
                                 "answer": {"removed": True, "by_kind": "human", "before_clear": True},
                                 "support": [A("event", "e1"), A("event", "e2")]})
        w.responses = good_responses(w.keys)
        rows = w.rows("1")
        self.assertEqual((rows["s1-005"]["verdict"], rows["s1-005"]["why"], rows["s1-005"]["met"]),
                         ("in", None, True))

    def test_a_gap_key_needs_a_kind_and_only_a_kind(self):
        w = World(self)
        s1 = w.keys["stage1"]
        s1[1]["answer"] = None                                    # an expected gap with no kind
        s1[2]["answer"] = None
        s1[2]["gap"] = "vibes"                                    # a kind the port does not define
        s1[3]["gap"] = "erased"                                   # an answer and a gap kind
        rows = w.rows("1")
        self.assertEqual({k: (r["verdict"], r["why"]) for k, r in rows.items()}, {
            "s1-000": ("in", None),
            "s1-001": ("unknown", "key: an expected-gap instance needs a gap kind"),
            "s1-002": ("unknown", "key: gap 'vibes' is not a gap kind"),
            "s1-003": ("unknown", "key: an answered instance carries a gap kind")})

    def test_a_gap_answer_in_a_scenario_is_unknown_never_out(self):
        w = World(self)
        q = {"item": A("item", "D1_00010"), "as_of": T}
        w.keys["stage2"].append({"id": "205-0", "cq": "CQ-2.05", "steps": [
            step(["ask", "CQ-1.05"], q,
                 {"type": "observe", "name": "o1", "key": "D1_00010", "read": "answer:CQ-1.05"}),
            step(["approve", "req-1"], {"as": "person_002"},
                 {"type": "act", "exit": 0, "code": None, "status": "approved", "effect_present": True}),
            step(["ask", "CQ-1.05"], q,
                 {"type": "observe", "name": "o2", "key": "D1_00010", "read": "answer:CQ-1.05"}),
            step(None, None, {"type": "attribute_transition", "key": "D1_00010", "attribute": "answer:CQ-1.05",
                              "before": "o1", "after": "o2", "from": {"status": "open", "reasons": []},
                              "to": {"status": "compliant", "reasons": []}}),
        ]})
        w.responses[keyof(["ask", "CQ-1.05"], q)] = {"out": {"answer": None, "evidence": [], "gap": "erased"}}
        rows = w.rows("2")
        self.assertEqual((rows["205-0"]["verdict"], rows["205-0"]["why"]), ("unknown", "step 3: gap: erased"))
        self.assertFalse(rows["205-0"]["met"])
        w.keys["stage2"][-1]["steps"] = [step(["ask", "CQ-1.05"], q,
                                              {"type": "ask", "cq": "CQ-1.05", "answer": {"status": "open", "reasons": []}})]
        rows = w.rows("2")
        self.assertEqual((rows["205-0"]["verdict"], rows["205-0"]["why"]), ("unknown", "step 0: gap: erased"))
        self.assertEqual(rows["204-0"]["verdict"], "in")          # two gaps are one unchanged state

    def test_an_unmet_presupposition_is_unknown(self):
        w = World(self)
        s1 = w.keys["stage1"]
        s1[0]["params"]["document"] = A("document", "D404")
        s1[1]["support"] = [A("event", "e1"), A("event", "e404")]
        s1[3]["answer"] = {"status": "open", "reasons": [A("event", "e404")]}
        w.responses = good_responses(w.keys)
        rows = w.rows("1")
        self.assertEqual(rows["s1-000"]["verdict"], "unknown")
        self.assertIn("parameter document", rows["s1-000"]["why"])
        self.assertEqual(rows["s1-001"]["why"], "presupposition: the key's support does not resolve in the slice")
        self.assertEqual(rows["s1-003"]["why"], "presupposition: the key's answer cites an address not in the slice")
        self.assertEqual(rows["s1-002"]["verdict"], "in")

    def test_evidence_not_returned_or_a_cap_that_cannot_be_stated_is_unknown(self):
        w = World(self)
        del w.responses[keyof(["ask", "CQ-1.03"], STAGE1[1]["params"])]["out"]["evidence"]
        w.responses[keyof(["ask", "CQ-1.07"], STAGE1[2]["params"])]["out"]["evidence"] = "e3"
        rows = w.rows("1")
        self.assertEqual((rows["s1-001"]["verdict"], rows["s1-001"]["why"]), ("unknown", "evidence not returned"))
        self.assertEqual(rows["s1-002"]["verdict"], "unknown")

        w = World(self)
        bad = copy.deepcopy(grade.load_templates())
        bad["CQ-1.03"]["min_evidence"]["over_cite"] = {"factor": 0, "floor": 3}
        bad["CQ-1.07"]["min_evidence"]["over_cite"] = {"factor": 3}
        self.addCleanup(setattr, grade, "load_templates", grade.load_templates)
        grade.load_templates = lambda: bad
        rows = w.rows("1")
        self.assertEqual(rows["s1-001"]["why"], "template: min_evidence.over_cite.factor is not a positive integer")
        self.assertEqual(rows["s1-002"]["why"], "template: min_evidence.over_cite.floor is not a positive integer")
        self.assertEqual(rows["s1-000"]["verdict"], "in")

    def test_evidence_is_capped_must_hold_the_support_and_must_resolve(self):
        w = World(self)
        ask = lambda i: w.responses[keyof(["ask", STAGE1[i]["cq"]], STAGE1[i]["params"])]["out"]
        ask(1)["evidence"] = [A("event", "e1")]                                         # lacks support
        ask(2)["evidence"] = [A("event", "e3")] + [A("event", e) for e in ("e1", "e2")] + [A("item", "D1_00010")]
        ask(3)["evidence"] = [A("event", "e2"), A("event", "e999")]                     # does not resolve
        ask(0)["evidence"] = [A("item", "D1_00010"), A("item", "D1_00020"), A("item", "D2_00010"),
                              A("document", "D1"), A("event", "e1"), A("event", "e2")]  # 6 = 3 x 2: at the cap
        rows = w.rows("1")
        self.assertEqual(rows["s1-001"]["why"], "evidence lacks 1 of 2 support addresses")
        self.assertEqual(rows["s1-002"]["why"], "evidence holds 4 addresses, over the cap of 3")
        self.assertEqual(rows["s1-003"]["why"], "1 evidence addresses do not resolve")
        self.assertEqual(rows["s1-000"]["verdict"], "in")
        self.assertEqual({rows[k]["verdict"] for k in ("s1-001", "s1-002", "s1-003")}, {"out"})

    def test_a_template_without_over_cite_has_no_cap(self):
        w = World(self)
        open_t = copy.deepcopy(grade.load_templates())
        del open_t["CQ-1.07"]["min_evidence"]["over_cite"]
        self.addCleanup(setattr, grade, "load_templates", grade.load_templates)
        grade.load_templates = lambda: open_t
        w.responses[keyof(["ask", "CQ-1.07"], STAGE1[2]["params"])]["out"]["evidence"] = \
            [A("event", e) for e in ("e1", "e2", "e3")] + [A("item", i[0]) for i in ITEMS]
        self.assertEqual(w.rows("1")["s1-002"]["verdict"], "in")


def daemon(cwd, argv):
    """Start a process in `cwd` that is not this process's descendant (it is re-parented); returns its pid."""
    r, wfd = os.pipe()
    pid = os.fork()
    if pid == 0:
        os.setsid()
        if os.fork() == 0:
            os.chdir(cwd)
            os.write(wfd, str(os.getpid()).encode())
            os.execv(argv[0], argv)
        os._exit(0)
    os.waitpid(pid, 0)
    os.close(wfd)
    out = os.read(r, 32)
    os.close(r)
    return int(out)


class Isolation(unittest.TestCase):
    """The grader refuses to grade when the candidate's code is loaded in its process or runs beside it, and names
    what it saw; nothing is written."""

    def refused(self, w, out_file=None):
        argv = w.argv("1") + (["--out", out_file] if out_file else [])
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            code = grade.main(argv)
        return code, json.loads(buf.getvalue())

    def test_a_clean_process_grades(self):
        self.assertEqual(grade.isolation(World(self).repo, []), [])

    def test_a_module_of_the_candidate_imported_into_the_grader_stops_grading(self):
        w = World(self)
        w.write(os.path.join(w.repo, "p2p_helpers.py"), "def answer():\n    return 42\n")
        sys.path.insert(0, w.repo)
        self.addCleanup(sys.modules.pop, "p2p_helpers", None)
        self.addCleanup(sys.path.remove, w.repo)
        __import__("p2p_helpers")
        out = os.path.join(w.root, "result.json")
        code, res = self.refused(w, out)
        self.assertEqual(code, grade.EXIT_REFUSED)
        self.assertEqual(res["refused"], "isolation")
        seen = {(s["kind"], s.get("name")) for s in res["saw"]}
        self.assertIn(("module", "p2p_helpers"), seen)
        self.assertIn(("sys.path", w.repo), seen)
        self.assertFalse(os.path.exists(out))
        self.assertEqual(w.calls(), [])

    def test_a_module_compiled_in_memory_stops_grading_whatever_it_is_called(self):
        w = World(self)
        m = types.ModuleType("json_helpers")
        exec("def read():\n    return []\n", m.__dict__)
        sys.modules["json_helpers"] = m
        self.addCleanup(sys.modules.pop, "json_helpers", None)
        code, res = self.refused(w)
        self.assertEqual(code, grade.EXIT_REFUSED)
        self.assertIn({"kind": "module", "name": "json_helpers", "file": None,
                       "saw": "compiled in memory, no source file"}, res["saw"])

    def test_a_candidate_process_running_beside_the_grader_stops_grading(self):
        w = World(self)
        w.save()
        pid = daemon(w.repo, [os.path.join(w.repo, "bin", "p2p"), "serve", "--port", "0"])
        self.addCleanup(lambda: os.kill(pid, signal.SIGKILL) if os.path.exists(f"/proc/{pid}") else None)
        for _ in range(50):
            if grade.foreign_processes(os.path.realpath(w.repo)):
                break
            time.sleep(0.1)
        code, res = self.refused(w)
        self.assertEqual(code, grade.EXIT_REFUSED)
        procs = [s for s in res["saw"] if s["kind"] == "process"]
        self.assertEqual([p["pid"] for p in procs], [pid])
        self.assertIn("serve", procs[0]["cmd"])
        self.assertIn("cwd " + os.path.realpath(w.repo), procs[0]["saw"])

    def test_keys_or_the_grader_inside_the_candidates_tree_stop_grading(self):
        w = World(self)
        w.keys_path = os.path.join(w.repo, "keys.json")
        code, res = self.refused(w)
        self.assertEqual(code, grade.EXIT_REFUSED)
        self.assertIn(("path", "keys"), {(s["kind"], s["name"]) for s in res["saw"]})

        w = World(self)
        copy_dir = os.path.join(w.repo, "example-check")
        os.makedirs(copy_dir)
        for f in ("grade.py", "templates.json"):
            shutil.copy(os.path.join(GRADER_DIR, f), copy_dir)
        p = subprocess.run([sys.executable, os.path.join(copy_dir, "grade.py")] + w.argv("1"),
                           capture_output=True, text=True, env={**os.environ, "PYTHONHASHSEED": "0"})
        self.assertEqual(p.returncode, grade.EXIT_REFUSED, p.stderr)
        names = {(s["kind"], s["name"]) for s in json.loads(p.stdout)["saw"]}
        self.assertIn(("path", "grader"), names)
        self.assertIn(("module", "__main__"), names)

    def test_a_self_check_from_inside_the_tree_grades_but_is_never_of_record(self):
        w = World(self)
        copy_dir = os.path.join(w.repo, "example-check")
        os.makedirs(copy_dir)
        for f in ("grade.py", "templates.json"):
            shutil.copy(os.path.join(GRADER_DIR, f), copy_dir)
        p = subprocess.run([sys.executable, os.path.join(copy_dir, "grade.py"), "--self-check"] + w.argv("1"),
                           capture_output=True, text=True)
        self.assertEqual(p.returncode, 0, p.stderr)
        res = json.loads(p.stdout)
        self.assertTrue(res["self_check"])
        self.assertEqual({(r["verdict"], r["self_check"]) for r in res["rows"]}, {("in", True)})

    def test_a_sitecustomize_planted_in_the_candidate_stops_the_grader_process(self):
        w = World(self)
        w.write(os.path.join(w.repo, "sitecustomize.py"), "import os\n")
        p = subprocess.run([sys.executable, os.path.join(GRADER_DIR, "grade.py")] + w.argv("1"),
                           capture_output=True, text=True, env={**os.environ, "PYTHONPATH": w.repo})
        self.assertEqual(p.returncode, grade.EXIT_REFUSED, p.stderr)
        saw = json.loads(p.stdout)["saw"]
        self.assertIn({"kind": "module", "name": "sitecustomize",
                       "file": os.path.realpath(os.path.join(w.repo, "sitecustomize.py")),
                       "saw": "in the candidate's tree"}, saw)
        self.assertEqual(w.calls(), [])


class Deterministic(unittest.TestCase):
    def test_the_same_inputs_give_the_same_bytes_across_processes_and_hash_seeds(self):
        w = World(self)
        w.keys["stage1"].append({"id": "s1-004", "cq": "CQ-1.03", "mode": "KP",
                                 "params": {"item": A("item", "D2_00010"), "as_of": T}, "answer": None,
                                 "gap": "archived", "support": []})                                # one expected gap, in
        w.responses = good_responses(w.keys)
        w.responses[keyof(["ask", "CQ-1.03"], STAGE1[1]["params"])]["out"]["answer"] = 2       # one out
        w.responses[keyof(["ask", "CQ-1.07"], STAGE1[2]["params"])] = {"raw": "oops"}          # one unknown
        argv = w.argv()
        outs = []
        for seed in ("0", "1", "4242", "random"):
            with contextlib.suppress(FileNotFoundError):
                os.remove(os.path.join(w.repo, "calls.log"))  # the stub's store: fresh for every run, as the grader's is
            p = subprocess.run([sys.executable, os.path.join(GRADER_DIR, "grade.py")] + argv, capture_output=True,
                               env={**os.environ, "PYTHONHASHSEED": seed})
            self.assertEqual(p.returncode, 0, p.stderr)
            outs.append(p.stdout)
        self.assertEqual(len(set(outs)), 1)
        res = json.loads(outs[0])
        digest = hashlib.sha256(open(os.path.join(GRADER_DIR, "grade.py"), "rb").read()).hexdigest()
        tdigest = hashlib.sha256(open(os.path.join(GRADER_DIR, "templates.json"), "rb").read()).hexdigest()
        self.assertEqual(res["grader"], {"version": grade.VERSION, "sha256": digest, "templates_sha256": tdigest})
        self.assertEqual({(r["grader"], r["grader_sha256"], r["templates_sha256"]) for r in res["rows"]},
                         {(grade.VERSION, digest, tdigest)})
        self.assertEqual(sorted({r["verdict"] for r in res["rows"]}), ["in", "out", "unknown"])


if __name__ == "__main__":
    unittest.main()
