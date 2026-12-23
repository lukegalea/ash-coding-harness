# Competency-question grader

Grades one competency-question (CQ) draw: the asker's run record (an
`AshAcceptance.AgentRun`, as JSON) against the draw's key file, under its
template (`../cq/cq.schema.json`). It is its own Mix project. It is built and
tested apart from the harness and from the app under test, and it never loads,
imports or names a module of that app.

```elixir
{:ok, row} = CqGrader.grade(template, {key_bytes, key_sha256}, agent_run_json)
row["verdict"] #=> "in" | "out" | "unknown"
```

| Module | What |
|---|---|
| `CqGrader` | `grade/4`: the isolation check, then the layers below, then one row |
| `CqGrader.Isolation` | refuses to grade when a module that is not the grader's own is loaded |
| `CqGrader.Key` | reads a key file, checks the hash the run record pinned, and refuses a malformed key or one that does not fit its template |
| `CqGrader.Compare` | the answer against the key, per answer type, `normalise` and `tolerance` |
| `CqGrader.Evidence` | the answer's citations, scored at source keys against the key's qualifying set |
| `CqGrader.Ref` | a cited reference reduced to the source key it names |
| `CqGrader.CqLib` | the CQ set library beside the templates (`../cq/cq_lib.exs`) |

**Three guarantees, each tested:**

1. **Isolation is checked, not assumed.** `grade/4` returns
   `{:error, {:isolation, modules}}` and grades nothing when a loaded module is
   neither the runtime's, Elixir's, the grader's build, nor in-memory code
   compiled from one of the grader's own source files. A module compiled from a
   string, or read from another build's beam file, is foreign whatever it is
   called.
2. **What was not measured is `unknown`, never `in`.** That covers no run, a run
   that did not complete, no answer, no key, a key whose bytes moved, a malformed
   key or one that does not fit its template, a draw that fails a presupposition,
   and evidence the run did not record or whose re-read was capped or failed.
3. **Evidence is graded at source keys, never at the app's type names.** What
   counts is the answer's own `refs`, and only those the run's reads returned. A
   citation the reads did not return counts against precision. The run's `refs`
   (what an answer may cite) are not scored themselves.

The evidence thresholds (`:min_recall`, `:min_precision`) default to 1.0 until
they are calibrated.

```sh
mix deps.get
mix format --check-formatted
mix compile --warnings-as-errors
mix test
```

The `grader` job in `.github/workflows/gate.yml` runs these steps.
