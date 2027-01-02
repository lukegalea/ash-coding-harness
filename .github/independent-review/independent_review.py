# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT
"""Set the commit status `independent-review` on a pull request's head commit.

A review is recorded by a comment on the pull request (not a review or a comment on a line)
by the repository owner's account. Its first line is exactly one of these, with the full sha
of the commit that was reviewed:

    Independent review at <40-character sha>: pass
    Independent review at <40-character sha>: changes needed

Any other first line records nothing: a short sha, bold, a quote, a code block, more words.
What follows the first line is free text.

The status of the head commit is
  - failure, when a "changes needed" for it was written or edited after the newest "pass";
  - success, when there is a "pass" for it;
  - success, when the pull request is Dependabot's and so is every commit in it, committed and
    signed by GitHub and with no co-author. One commit by anyone else and it needs a review
    like any other. So does one that changes this check: its copies in the other repositories
    have to change with it;
  - pending otherwise, so also after every push;
  - error, when this script failed. When it could not even read the pull request it sets
    nothing, and its run fails.

A commit this never ran for has no status: one on a fork's pull request, or on one with a
merge conflict, until there is a comment.

The status belongs to the commit, not to the branch it would be merged into: a pull request
moved to another base branch keeps it, and needs a new review all the same.

It stops accidents, not someone determined: whoever can write comments as the owner can
record a review that never happened.

Run by .github/workflows/independent-review.yml, tested by test_independent_review.py.
"""

import http.client
import json
import os
import re
import sys
import time
import urllib.request

CONTEXT = "independent-review"
RECORD = re.compile(r"Independent review at ([0-9a-f]{40}): (pass|changes needed)")
DEPENDABOT = "dependabot[bot]"
# The committer of every commit GitHub makes itself, Dependabot's among them.
GITHUB_COMMITTER = "web-flow"
CO_AUTHOR = re.compile(r"^\s*co-authored-by\s*:", re.IGNORECASE | re.MULTILINE)
# This check's own files.
CHECK_FILES = (".github/workflows/independent-review.yml", ".github/independent-review/")
# Seconds before each new try of a failed request.
RETRY_AFTER = (1, 3, 9)


def recorded(body):
    """The (sha, verdict) a comment records, or None."""
    first_line = (body or "").split("\n", 1)[0].removesuffix("\r")
    match = RECORD.fullmatch(first_line)
    return match and match.groups()


def login(user):
    return (user or {}).get("login")


def from_dependabot(pull, commits, sha):
    # An amended or rebased commit keeps its author but loses GitHub's signature.
    return (
        login(pull["user"]) == DEPENDABOT
        and len(commits) == pull["commits"]
        and commits[-1]["sha"] == sha
        and all(
            login(c["author"]) == DEPENDABOT
            and login(c["committer"]) == GITHUB_COMMITTER
            and c["commit"]["verification"]["verified"]
            and not CO_AUTHOR.search(c["commit"]["message"])
            for c in commits
        )
    )


def changes_check(pull, files):
    # GitHub lists 3000 files at most: a list that is not whole may leave one of them out.
    return len(files) != pull["changed_files"] or any(
        name.startswith(CHECK_FILES)
        for file in files
        for name in (file["filename"], file.get("previous_filename", ""))
    )


def decide(owner, sha, comments, dependabot_only):
    """The (state, description, comment) for the commit `sha`; the comment may be None."""
    found = {"pass": [], "changes needed": []}
    for comment in comments:
        record = recorded(comment["body"])
        if record and record[0] == sha and login(comment["user"]) == owner:
            found[record[1]].append(comment)

    # A pass counts from when it was written, a "changes needed" from its last edit, so that
    # editing an old comment can turn the status red and never green over a later verdict.
    passed = max(found["pass"], key=lambda c: (c["created_at"], c["id"]), default=None)
    for comment in found["changes needed"]:
        if passed is None or comment["updated_at"] >= passed["created_at"]:
            return "failure", "The review of this commit asks for changes", comment
    if passed:
        return "success", "A passed review of this commit is recorded", passed
    if dependabot_only:
        return "success", "Only Dependabot's own commits: no review needed", None
    return "pending", "Waiting for a recorded review of exactly this commit", None


class GitHub:
    def __init__(self, api, repository, token):
        self.base = f"{api}/repos/{repository}"
        self.token = token

    def request(self, path, data=None):
        request = urllib.request.Request(
            self.base + path,
            data=None if data is None else json.dumps(data).encode(),
            headers={
                "Accept": "application/vnd.github+json",
                "Authorization": f"Bearer {self.token}",
                "Content-Type": "application/json",
                "X-GitHub-Api-Version": "2022-11-28",
            },
        )
        # Every request here reads, or sets the same status again, so each may be repeated.
        for delay in (*RETRY_AFTER, None):
            try:
                with urllib.request.urlopen(request, timeout=15) as response:
                    return json.load(response)
            except (OSError, http.client.HTTPException, ValueError) as error:
                if delay is None:
                    raise
                print(f"{request.get_method()} {path} failed ({error}): again in {delay}s")
                time.sleep(delay)

    def all(self, path):
        items, page = [], 1
        while True:
            batch = self.request(f"{path}?per_page=100&page={page}")
            items += batch
            if len(batch) < 100:
                return items
            page += 1


def main(env):
    with open(env["GITHUB_EVENT_PATH"], encoding="utf-8") as file:
        event = json.load(file)
    number = int((event.get("issue") or event["pull_request"])["number"])
    owner = event["repository"]["owner"]["login"]
    repository = env["GITHUB_REPOSITORY"]
    github = GitHub(env["GITHUB_API_URL"], repository, env["GITHUB_TOKEN"])
    run_url = f"{env['GITHUB_SERVER_URL']}/{repository}/actions/runs/{env['GITHUB_RUN_ID']}"

    def set_status(sha, state, description, url):
        status = {"context": CONTEXT, "state": state, "description": description}
        github.request(f"/statuses/{sha}", {**status, "target_url": url})
        print(f"{CONTEXT} on {sha} (#{number}): {state}. {description}")

    # The head now, not the event's: a run can wait, or be run again, after a push.
    try:
        pull = github.request(f"/pulls/{number}")
    except Exception:
        print(
            f"::error title={CONTEXT}::Pull request #{number} could not be read, so no status "
            "was set and an older one may still stand. Run this again."
        )
        raise
    sha = pull["head"]["sha"]
    try:
        comments = github.all(f"/issues/{number}/comments")
        dependabot_only = (
            login(pull["user"]) == DEPENDABOT
            and from_dependabot(pull, github.all(f"/pulls/{number}/commits"), sha)
            and not changes_check(pull, github.all(f"/pulls/{number}/files"))
        )
        state, description, comment = decide(owner, sha, comments, dependabot_only)
    except Exception:
        # Never leave an older verdict standing on a comment that could not be read.
        set_status(sha, "error", "The check failed: run its workflow run again", run_url)
        raise
    set_status(sha, state, description, comment["html_url"] if comment else run_url)


if __name__ == "__main__":
    sys.exit(main(os.environ))
