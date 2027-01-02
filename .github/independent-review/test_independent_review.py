# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT
"""python3 -B -m unittest discover -s .github/independent-review"""

import contextlib
import http.server
import io
import json
import pathlib
import re
import tempfile
import threading
import unittest
import unittest.mock
import urllib.error
import urllib.parse

import independent_review as check

OWNER = "octo-owner"
SHA = "0123456789abcdef0123456789abcdef01234567"
OTHER = "f" * 40
PASS = f"Independent review at {SHA}: pass"
CHANGES = f"Independent review at {SHA}: changes needed"


def comment(body, at=1, edited=None, user=OWNER):
    stamp = "2027-01-02T03:04:{:02d}Z".format
    return {
        "id": at,
        "body": body,
        "user": user and {"login": user},
        "created_at": stamp(at),
        "updated_at": stamp(edited or at),
        "html_url": f"https://github.test/comment/{at}",
    }


# As Dependabot writes it.
MESSAGE = "Bump a from 1 to 2\n\nSigned-off-by: dependabot[bot] <support@github.test>"


def commit(sha, author=check.DEPENDABOT, verified=True, committer="web-flow", message=MESSAGE):
    return {
        "sha": sha,
        "author": author and {"login": author},
        "committer": committer and {"login": committer},
        "commit": {"message": message, "verification": {"verified": verified}},
    }


def pull(user=OWNER, commits=1, sha=SHA, files=1):
    return {
        "user": {"login": user},
        "commits": commits,
        "changed_files": files,
        "head": {"sha": sha},
    }


class RecordedTest(unittest.TestCase):
    def test_the_two_lines(self):
        self.assertEqual(check.recorded(PASS), (SHA, "pass"))
        self.assertEqual(check.recorded(CHANGES), (SHA, "changes needed"))
        self.assertEqual(check.recorded(PASS + "\r\n\r\nWhat I read."), (SHA, "pass"))
        self.assertEqual(check.recorded(PASS + "\n" + CHANGES), (SHA, "pass"))

    def test_anything_else_records_nothing(self):
        for body in [
            None,
            "",
            f"\n{PASS}",
            f"Done.\n{PASS}",
            f" {PASS}",
            f"    {PASS}",
            f"{PASS} ",
            f"{PASS}.",
            f"{PASS}ed",
            f"{PASS}\r{CHANGES}",
            f"{PASS}\u2028more",
            f"> {PASS}",
            f"`{PASS}`",
            f"```\n{PASS}\n```",
            f"<!-- {PASS} -->",
            f"Independent review at {SHA}: **pass**",
            f"Independent review at {SHA}: fail",
            f"Independent review at {SHA}: Pass",
            f"Independent review at {SHA}:pass",
            f"independent review at {SHA}: pass",
            f"Independent review at {SHA[:8]}: pass",
            f"Independent review at {SHA[:39]}: pass",
            f"Independent review at {SHA}0: pass",
            f"Independent review at {SHA.upper()}: pass",
            f"Independent review at https://github.test/commit/{SHA}: pass",
            f"Independent review at {SHA}: pass $(touch /tmp/x)",
        ]:
            with self.subTest(body=body):
                self.assertIsNone(check.recorded(body))


class DecideTest(unittest.TestCase):
    def state(self, *comments, dependabot_only=False):
        return check.decide(OWNER, SHA, comments, dependabot_only)[0]

    def test_pending_without_a_record(self):
        self.assertEqual(self.state(), "pending")
        self.assertEqual(self.state(comment("Looks good")), "pending")

    def test_only_the_head_commit_counts(self):
        self.assertEqual(self.state(comment(PASS.replace(SHA, OTHER))), "pending")
        self.assertEqual(
            self.state(comment(PASS, 1), comment(CHANGES.replace(SHA, OTHER), 2)), "success"
        )

    def test_only_the_owner_counts(self):
        for user in ["someone", f"{OWNER}2", OWNER.upper(), "github-actions[bot]", None]:
            with self.subTest(user=user):
                self.assertEqual(self.state(comment(PASS, user=user)), "pending")
        self.assertEqual(
            self.state(comment(PASS, 1), comment(CHANGES, 2, user="someone")), "success"
        )

    def test_the_later_verdict_counts(self):
        self.assertEqual(self.state(comment(PASS)), "success")
        self.assertEqual(self.state(comment(CHANGES)), "failure")
        self.assertEqual(self.state(comment(PASS, 1), comment(CHANGES, 2)), "failure")
        self.assertEqual(self.state(comment(CHANGES, 1), comment(PASS, 2)), "success")
        self.assertEqual(
            self.state(comment(PASS, 1), comment(CHANGES, 2), comment(PASS, 3)), "success"
        )

    def test_an_edit_can_turn_it_red_and_never_green_over_a_later_verdict(self):
        edited_pass = comment(PASS, 1, edited=3)
        self.assertEqual(self.state(edited_pass), "success")
        self.assertEqual(self.state(edited_pass, comment(CHANGES, 2)), "failure")
        self.assertEqual(self.state(comment(CHANGES, 1, edited=3), comment(PASS, 2)), "failure")

    def test_dependabot_needs_no_record_but_changes_needed_still_counts(self):
        self.assertEqual(self.state(dependabot_only=True), "success")
        self.assertEqual(self.state(comment(CHANGES), dependabot_only=True), "failure")


class DependabotTest(unittest.TestCase):
    def only(self, commits, user=check.DEPENDABOT, count=None):
        count = len(commits) if count is None else count
        return check.from_dependabot(pull(user, count), commits, SHA)

    def test_its_own_signed_commits(self):
        self.assertTrue(self.only([commit(SHA)]))
        self.assertTrue(self.only([commit(OTHER), commit(SHA)]))

    def test_anything_else(self):
        for name, commits, rest in [
            ("another author's pull request", [commit(SHA)], {"user": OWNER}),
            ("a commit pushed on top", [commit(OTHER), commit(SHA, OWNER)], {}),
            ("a commit underneath", [commit(OTHER, OWNER), commit(SHA)], {}),
            ("an unknown author", [commit(SHA, None)], {}),
            ("an amended commit", [commit(SHA, verified=False)], {}),
            ("a commit GitHub did not make", [commit(SHA, committer=OWNER)], {}),
            ("its name as the committer", [commit(SHA, committer=check.DEPENDABOT)], {}),
            ("an unknown committer", [commit(SHA, committer=None)], {}),
            ("a co-author", [commit(SHA, message=f"{MESSAGE}\nCo-authored-by: A <a@b.test>")], {}),
            ("one in small letters", [commit(SHA, message="Bump\r\n\r\nco-authored-by: A")], {}),
            ("one underneath", [commit(OTHER, message="B\n\nCo-Authored-By: A"), commit(SHA)], {}),
            ("another head", [commit(OTHER)], {}),
            ("commits the list leaves out", [commit(SHA)], {"count": 251}),
        ]:
            with self.subTest(name):
                self.assertFalse(self.only(commits, **rest))

    def test_a_change_to_the_check_itself(self):
        workflow = ".github/workflows/independent-review.yml"
        for name, files, count, changes in [
            ("another workflow", [{"filename": ".github/workflows/ci.yml"}], 1, False),
            ("the workflow", [{"filename": "mix.lock"}, {"filename": workflow}], 2, True),
            ("the script", [{"filename": ".github/independent-review/new.py"}], 1, True),
            ("moved away", [{"filename": "a.yml", "previous_filename": workflow}], 1, True),
            ("a list that is not whole", [{"filename": "mix.lock"}], 3001, True),
        ]:
            with self.subTest(name):
                self.assertEqual(check.changes_check(pull(files=count), files), changes)


class FakeGitHub(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        url = urllib.parse.urlsplit(self.path)
        if self.fails():
            return
        found = self.server.answers.get(url.path.removeprefix("/repos/octo-owner/repo"))
        if isinstance(found, list):
            page = int(urllib.parse.parse_qs(url.query)["page"][0])
            found = found[(page - 1) * 100 : page * 100]
        self.answer(500 if found is None else 200, found)

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.fails():
            return
        self.server.statuses.append((self.path.rsplit("/", 1)[1], body))
        self.answer(201, {})

    def fails(self):
        """Fails the first `failures` requests for each path."""
        path = (self.command, self.path)
        self.server.tries[path] = self.server.tries.get(path, 0) + 1
        if failing := self.server.tries[path] <= self.server.failures:
            self.answer(502, None)
        return failing

    def answer(self, code, body):
        self.send_response(code)
        self.end_headers()
        self.wfile.write(json.dumps(body).encode())

    def log_message(self, *args):
        pass


class MainTest(unittest.TestCase):
    """The whole script against a local server, with payloads in the shape GitHub sends."""

    repository = {"full_name": "octo-owner/repo", "owner": {"login": OWNER}}
    commented = {
        "action": "created",
        "issue": {"number": 7, "pull_request": {"url": "https://api.github.test/pulls/7"}},
        "comment": comment(PASS),
        "repository": repository,
    }
    pushed = {
        "action": "synchronize",
        "number": 7,
        "pull_request": {"number": 7, "head": {"sha": OTHER}},
        "repository": repository,
    }

    def run_main(self, event, answers, failures=0):
        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), FakeGitHub)
        server.answers, server.statuses = answers, []
        server.tries, server.failures = {}, failures
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        with tempfile.TemporaryDirectory() as folder:
            path = pathlib.Path(folder, "event.json")
            path.write_text(json.dumps(event), encoding="utf-8")
            env = {
                "GITHUB_API_URL": f"http://127.0.0.1:{server.server_port}",
                "GITHUB_EVENT_PATH": str(path),
                "GITHUB_REPOSITORY": "octo-owner/repo",
                "GITHUB_RUN_ID": "99",
                "GITHUB_SERVER_URL": "https://github.test",
                "GITHUB_TOKEN": "token",
            }
            output = io.StringIO()
            try:
                with (
                    contextlib.redirect_stdout(output),
                    unittest.mock.patch.object(check.time, "sleep") as sleep,
                ):
                    check.main(env)
            finally:
                self.statuses, self.output = server.statuses, output.getvalue()
                self.slept = [call.args[0] for call in sleep.call_args_list]
        [(sha, status)] = self.statuses
        self.assertEqual(status["context"], "independent-review")
        self.assertLessEqual(len(status["description"]), 140)
        return sha, status["state"], status["target_url"]

    def test_a_pass_on_the_third_page(self):
        comments = [comment("Chatter") for _ in range(200)] + [comment(PASS, 9)]
        answers = {"/pulls/7": pull(), "/issues/7/comments": comments}
        self.assertEqual(
            self.run_main(self.commented, answers),
            (SHA, "success", "https://github.test/comment/9"),
        )

    def test_the_comment_is_gone_again(self):
        answers = {"/pulls/7": pull(), "/issues/7/comments": []}
        self.assertEqual(
            self.run_main({**self.commented, "action": "deleted"}, answers),
            (SHA, "pending", "https://github.test/octo-owner/repo/actions/runs/99"),
        )

    def test_a_push_makes_it_pending_on_the_head_as_it_is_now(self):
        answers = {"/pulls/7": pull(), "/issues/7/comments": [comment(PASS.replace(SHA, OTHER))]}
        self.assertEqual(self.run_main(self.pushed, answers)[:2], (SHA, "pending"))

    def test_dependabot(self):
        answers = {
            "/pulls/7": pull(check.DEPENDABOT),
            "/issues/7/comments": [],
            "/pulls/7/commits": [commit(SHA)],
            "/pulls/7/files": [{"filename": "mix.lock"}],
        }
        self.assertEqual(self.run_main(self.pushed, answers)[:2], (SHA, "success"))
        answers["/pulls/7/files"] = [{"filename": ".github/workflows/independent-review.yml"}]
        self.assertEqual(self.run_main(self.pushed, answers)[:2], (SHA, "pending"))
        answers["/issues/7/comments"] = [comment(PASS)]
        self.assertEqual(self.run_main(self.pushed, answers)[:2], (SHA, "success"))

    def test_comments_that_cannot_be_read_are_an_error_not_an_old_verdict(self):
        with self.assertRaises(urllib.error.HTTPError):
            self.run_main(self.commented, {"/pulls/7": pull()})
        [(sha, status)] = self.statuses
        self.assertEqual((sha, status["state"]), (SHA, "error"))

    def test_a_request_that_fails_is_tried_again(self):
        answers = {"/pulls/7": pull(), "/issues/7/comments": [comment(PASS)]}
        self.assertEqual(self.run_main(self.commented, answers, failures=3)[1], "success")
        self.assertEqual(self.slept, [1, 3, 9] * 3)

    def test_a_pull_request_that_cannot_be_read_fails_the_run_and_says_so(self):
        for event in (self.commented, self.pushed):
            with self.assertRaises(urllib.error.HTTPError):
                self.run_main(event, {})
            self.assertEqual(self.statuses, [])
            self.assertEqual(self.slept, [1, 3, 9])
            self.assertRegex(self.output, r"(?m)^::error .*#7 could not be read")


class WorkflowTest(unittest.TestCase):
    """The workflow file as text: the standard library reads no YAML."""

    folder = pathlib.Path(__file__).parent.parent / "workflows"

    def setUp(self):
        text = (self.folder / "independent-review.yml").read_text(encoding="utf-8")
        lines = [re.sub(r"(^| +)#.*", "", line) for line in text.splitlines()]
        self.lines = [line for line in lines if line.strip()]
        self.text = "\n".join(self.lines)
        # Folded (`>-`) values on one line.
        self.flat = " ".join(self.text.split())

    def test_the_events(self):
        block = self.text.partition("\non:\n")[2].partition("\npermissions:")[0]
        self.assertEqual(
            block.splitlines(),
            [
                "  issue_comment:",
                "    types: [created, edited, deleted]",
                "  pull_request:",
                "    types: [opened, synchronize, reopened]",
            ],
        )
        self.assertNotIn("pull_request_target", self.text)

    def test_the_token_has_three_permissions_in_one_job(self):
        self.assertEqual(
            [line for line in self.lines if "permissions:" in line],
            ["permissions: {}", "    permissions:"],
        )
        block = self.text.partition("\n    permissions:\n")[2].partition("\n    steps:")[0]
        self.assertEqual(
            block.splitlines(),
            ["      contents: read", "      pull-requests: read", "      statuses: write"],
        )
        jobs = self.text.partition("\njobs:\n")[2]
        self.assertEqual(re.findall(r"^  \S.*", jobs, re.MULTILINE), ["  record:"])

    def test_it_checks_out_once_and_runs_only_the_script(self):
        steps = self.text.partition("\n    steps:\n")[2]
        self.assertEqual(len(re.findall(r"^      - ", steps, re.MULTILINE)), 2)
        [action] = re.findall(r"\buses: *(.*)", self.text)
        self.assertRegex(action, r"\Aactions/checkout@[0-9a-f]{40}\Z")
        self.assertIn("          persist-credentials: false", self.lines)
        self.assertEqual(
            re.findall(r"\brun: *(.*)", self.text),
            ["python3 .github/independent-review/independent_review.py"],
        )
        root = self.folder.parent.parent
        self.assertTrue((root / ".github/independent-review/independent_review.py").is_file())

    def test_it_never_checks_out_the_pull_request(self):
        refs = [line.strip() for line in self.lines if re.match(r" *(- )?ref:", line)]
        self.assertEqual(
            refs,
            [
                "ref: ${{ github.event_name == 'issue_comment' && github.workflow_sha || "
                "github.event.repository.default_branch }}"
            ],
        )
        self.assertEqual(self.text.count("actions/checkout@"), 1)
        for head in ("head.sha", "head.ref", "head_ref", "github.sha", "github.ref", "refs/pull"):
            self.assertNotIn(head, self.text)

    def test_it_runs_for_pull_requests_and_not_for_issues_or_forks(self):
        self.assertIn(
            "if: >- (github.event_name == 'issue_comment' && github.event.issue.pull_request) || "
            "(github.event_name == 'pull_request' && "
            "github.event.pull_request.head.repo.full_name == github.repository) runs-on:",
            self.flat,
        )

    def test_no_run_is_cancelled_half_way_and_a_forks_takes_no_comments_place(self):
        self.assertIn("  cancel-in-progress: false", self.lines)
        self.assertIn(
            " concurrency: group: >- independent-review-"
            "${{ github.event.issue.number || github.event.pull_request.number }}"
            "${{ github.event_name == 'pull_request' && "
            "github.event.pull_request.head.repo.full_name != github.repository "
            "&& '-fork' || '' }} cancel-in-progress: false jobs:",
            self.flat,
        )

    def test_no_job_has_the_status_name(self):
        for path in self.folder.glob("*.y*ml"):
            jobs = path.read_text(encoding="utf-8").partition("\njobs:")[2]
            names = re.findall(r"^  ([\w-]+):|^    name: *(.+?) *$", jobs, re.MULTILINE)
            names = {part.strip("\"'") for pair in names for part in pair}
            self.assertNotIn(check.CONTEXT, names, path.name)


if __name__ == "__main__":
    unittest.main()
