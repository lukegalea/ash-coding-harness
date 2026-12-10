# A/B evaluator (plan A2.3): runs OUTSIDE the agent's tool surface.
#
#   mix run priv/bench/evaluate.exs <worktree> <mission_dir> <ticket_id>
#
# - The ticket's check script is found by `Harness.Mission.Catalogue.check_path/3`, the same
#   rule the mission's AC-check probe uses: a `check:` line, else `checks/<prefix>.exs`
#   when that file exists. createdb harness_chk_<id> (ignore "already exists"),
#   PGDATABASE=harness_chk_<id> mix ecto.migrate, then mix run <check> — both from
#   <worktree>/harness, with the driver's HARNESS_BENCH_* / catalogue variables removed.
# - A code ticket (r*/f*) with no check script must say `check: suite`; otherwise the
#   evaluator refuses it (resolved=false): a ticket scored by a green suite alone passes
#   on a change that does nothing.
# - Every r*/f* ticket additionally gets the SUITE check
#   (Harness.Mission.WorkspaceOps.run_tests/1): pass iff green, or every
#   failing test file in the tail is the known pool-4321 flake.
# - Prints one line (exit 0 always; the row carries the result):
#   EVAL <id> resolved=<true|false|na> suite=<pass|fail|flake|na> detail="..."
#
# NOTE (plan deviation, forced by the schema): Steps and Invocations carry
# no execution-window timestamps, so per-call durations cannot be replayed
# here; B0's overhead attribution uses run counters + invocation targets.

require Ash.Query

alias Harness.Mission.WorkspaceOps

# argv: <worktree> <mission_dir> <ticket_id> [<omp transcript>]
# The 4th arg is the omp arm's JSON transcript: the evaluator checks the
# ticket's `expect:` strings against the RAW transcript text (expect
# strings are code identifiers; JSON escaping never alters them, and the
# events carry the message payload verbatim). The probe verifies the transcript
# schema before any counted run.
{worktree, mission_dir, ticket_id, transcript} =
  case System.argv() do
    [w, m, t] -> {w, m, t, nil}
    [w, m, t, tr] -> {w, m, t, tr}
    _ -> raise "usage: evaluate.exs <worktree> <mission_dir> <ticket_id> [transcript]"
  end

ticket_path = Path.join([mission_dir, "tickets", "#{ticket_id}.md"])
ticket = File.read!(ticket_path)

expects =
  Regex.scan(~r/^\s+-\s+"(.*)"\s*$/m, ticket)
  |> Enum.map(fn [_, e] -> e end)

transcript_text = if transcript, do: File.read!(transcript), else: nil

parsed = Harness.Mission.Catalogue.parse_ticket(ticket)
check_path = Harness.Mission.Catalogue.check_path(mission_dir, ticket_id, parsed)
undeclared? = Harness.Mission.Catalogue.undeclared_check?(mission_dir, ticket_id, parsed)

suite_applies? = Harness.Mission.Catalogue.code?(ticket_id)

db_name = "#{System.get_env("HARNESS_CHK_DB_PREFIX") || "harness_chk_"}#{ticket_id}"
harness_dir = Path.join(worktree, "harness")

sh = fn cmd ->
  case System.cmd("/bin/sh", ["-c", cmd], env: Harness.Mission.Checks.child_env()) do
    {out, code} -> {Harness.Mission.Checks.scrub(out), code}
    # System.cmd raises ErlangError when the shell cannot spawn; treat as rc 127
    _ -> {"spawn failed", 127}
  end
end

# --- check script ------------------------------------------------------------

# `cmd`'s own exit code and the last lines of its output. A pipe into `tail` would report
# tail's exit code, so a failing check or migration would read as a pass (it did, in every
# rep); the output goes to a file and the shell exits with the command's code.
run_tail = fn dir, cmd ->
  log =
    Path.join(System.tmp_dir!(), "eval-#{ticket_id}-#{System.unique_integer([:positive])}.log")

  {out, rc} =
    sh.("cd #{dir} && { #{cmd} > #{log} 2>&1; rc=$?; tail -n 5 #{log}; rm -f #{log}; exit $rc; }")

  {out, rc}
end

{check_ok, check_detail} =
  if check_path do
    sh.("createdb #{db_name} 2>&1 | grep -q 'already exists' || true")

    {mig_out, mig_rc} =
      run_tail.(harness_dir, "timeout 600 env PGDATABASE=#{db_name} mix ecto.migrate")

    if mig_rc == 0 do
      {out, rc} =
        run_tail.(harness_dir, "timeout 600 env PGDATABASE=#{db_name} mix run #{check_path}")

      lines = out |> String.split("\n") |> Enum.reject(&(String.trim(&1) == ""))

      last =
        Enum.find(Enum.reverse(lines), List.last(lines) || "", &String.contains?(&1, "CHECK "))

      sh.("dropdb --if-exists #{db_name} 2>/dev/null; true")

      {rc == 0, if(rc == 0, do: last, else: "check failed rc=#{rc}: #{last}")}
    else
      sh.("dropdb --if-exists #{db_name} 2>/dev/null; true")
      {false, "migrate rc=#{mig_rc}: #{String.replace(mig_out, "\n", " ")}"}
    end
  else
    if undeclared? do
      {false,
       "no check declared for code ticket #{ticket_id} (add a check script, or `check: suite`)"}
    else
      {nil, "no check script"}
    end
  end

# --- suite check (r*/f* only) ------------------------------------------------

{suite, suite_detail} =
  if suite_applies? do
    case WorkspaceOps.run_tests(worktree) do
      {:ok, 0, _out} ->
        {:pass, "0 failures"}

      {:ok, _code, out} ->
        # Failure headers only (Harness.Bench.Suite): warning locations in
        # the tail are not failures.
        case Harness.Bench.Suite.classify(out) do
          {:flake, files} -> {:flake, Enum.join(files, ",")}
          {:fail, []} -> {:fail, "no failure header in tail: " <> String.slice(out, -200, 200)}
          {:fail, files} -> {:fail, Enum.take(files, 3) |> Enum.join(",")}
        end

      {:error, {:spawn_failed, msg}} ->
        {:fail, "spawn_failed: #{msg}"}

      {:error, {code, out}} ->
        {:fail, "rc=#{code}: #{String.slice(out, 0, 200)}"}
    end
  else
    {:na, "locator ticket"}
  end

# --- verdict -----------------------------------------------------------------
# resolved: the check script (when present) AND the suite (when it runs)
# must both be green. Locator tickets (no check, no suite) are resolved by
# run_bench's expect rule, not here — hence `na`.

resolved =
  cond do
    check_ok == false ->
      false

    suite in [:fail] ->
      false

    transcript != nil and expects != [] ->
      Enum.all?(expects, &String.contains?(transcript_text, &1))

    check_ok == nil and suite == :na ->
      :na

    true ->
      true
  end

detail =
  Enum.reject(
    [check_detail, suite_detail],
    &(&1 in [nil, "", "no check script", "locator ticket"])
  )
  |> Enum.join(" | ")

detail = if detail == "", do: "ok", else: detail

IO.puts("EVAL #{ticket_id} resolved=#{resolved} suite=#{suite} detail=\"#{detail}\"")
