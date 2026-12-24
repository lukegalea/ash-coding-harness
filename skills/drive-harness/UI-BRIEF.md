# UI brief: rendering and driving runs through the Drive surface

This is the integration brief for a UI (or any orchestrating surface) sitting on the
Drive verbs. The contract itself is [SKILL.md](SKILL.md) — read it first; this file
covers the shapes and caveats a interface needs. Everything here is verified against
the shipped module, not intentions.

## Verb map

| Verb | Returns | UI rendering notes |
|---|---|---|
| `harness submit task.md (--repo <path> [--base <commit>] \| --workspace <id>) [--agent <key>]` | `{run_id, mission_id, workspace_id, branch}` | Keep the `run_id`: no verb lists runs yet (tracking issue open for a list-read). Refusals come back as reasons (no test command, no path scope) — render them as form validation, not errors. Unknown flags are ignored without a word, so never rely on one |
| `harness status <run>` | `status` (`queued`, `running`, `waiting`, `completed`, `failed`, `cancelled`), `blocked_on`, `reading` (`moving`, `thinking`, `waiting_on_person`, `stalled`, `paused`, `not_known`, or the end state), `step`, `tool_calls`, `repairs`, `deadline_at`, `error_code`, `blocked_reason`, `parks`, `model` | `reading` is the live pulse for the activity view; `deadline_at` drives the countdown; `blocked_reason` is the honest park explanation — surface it verbatim |
| `harness events <run> [--since <cursor>]` | tool calls after the cursor (`seq`, `tool`, `status` (`ok`, `refused`, `error`), `exit_code`, `at`) and the next `cursor` | Cursor-paginated, oldest first — poll on backoff (for example 5 s while `running`, 30 s otherwise) and append by `seq`. Result text is not in events by design (the journal holds it): render the call stream, not outputs |
| `harness diff <run>` | `files`, `patch`, `digest`, `outside_scope` | `outside_scope` non-empty is a scope violation — banner it. The `digest` is required by `accept` |
| `harness verdict <run>` | `verdict`, criteria (`id`, `verdict`, `stage`, `reasons`), `decision`, the run's final `answer`, `ended` (`status`, `error_code`, `repairs`), `cost` (`tool_calls` against `tool_calls_limit`, `tokens` against `tokens_limit`) | The cost pairs render directly as bars. A judged criterion can end in `review` — that is the design (person-loop), not a failure; render `unknown` as review, never as not-met |
| `harness accept <run> --digest <digest> [--note ..]` | commits the diff to the task's branch `harness/<key>` | Digest guard: only a digest from a diff the reviewer actually fetched is valid — the harness never approves an unread diff. Re-accept is harmless (`commit: null`), so the button is idempotent |
| `harness reject <run> --reason ..` | error unless the run is waiting in review | Review-gated only |
| `harness repair <run> --note ..` | re-queues a review-waiting run with the note as a repair turn | Also the resume-with-note path for a parked run |

## The person gate is the core screen

A run in `status: waiting` with `reading: waiting_on_person` is the harness asking for
a human. The required flow is: `diff` → read → `accept --digest` / `reject --reason` /
`repair --note`. Wire exactly those three actions to that state; no other verb needs a
button there. `blocked_on` distinguishes the flavours: `review`, `approval`, `human`,
`stuck`, `budget`, `limit`.

## Caveats to design for (current tip)

1. **Tool-call envelope (open issue):** long missions can park around a hundred tool
   calls with `blocked_on` set. Show the park state immediately and offer
   `repair --note` as the resume. The park is honest instrumentation, not an error.
2. **Judged criteria end in review:** any non-deterministic criterion waits for a
   person until the judge calibration passes upstream. Render `unknown` as review.
3. **Serial local runs:** the local fleet takes one mission at a time — queue
   interface-side. `--agent` selects the model key; cloud keys are owner-set
   environment, never UI-set.
4. **Run discovery:** until a list verb lands, the interface must remember the run ids
   it submitted. The list-read proposal is filed; its shape (filter by status,
   cursor pagination) is stable — design the runs table around it.

## Error handling

Every verb exits non-zero with an error code on failure. Refused submits return
machine-readable reasons. `reject` and `repair` on a run not waiting in review are
errors by design — check `status` first if the run may have moved.

## Relationship to ash_studio

The Studio Review and Atlas primitives are the right rendering shell; this surface
needs no new harness code beyond the list-read. Read-only surfaces first (runs table,
status, events timeline, diff, verdict), the person-gate buttons last.
