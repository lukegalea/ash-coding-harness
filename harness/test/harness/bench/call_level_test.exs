defmodule Harness.Bench.CallLevelTest do
  @moduledoc """
  The call-level instruments on SYNTHETIC journals whose answers are worked out by hand in the
  comments. Two runs carry every case: run A (the edit interface) and run B (the shell / `run`
  interface). A result is padded to an exact byte size so the token estimate (`div(bytes + 3, 4)`)
  is known: 100 bytes is 25 tokens, 200 bytes is 50.

  Run A, `apply_edit` calls (idx: path outcome step; idx 3 is a `grep`, not an edit call):

      0 p1 route-rejected  1      4 p2 no_match         4      8 p5 failed  8
      1 p1 ok              2      5 p2 ok               5      9 p5 failed  8   (same step as 8)
      2 p2 stale_file      3      6 p3 stale_file       6
      3 grep               4      7 p4 ok               7

  Run B, exec calls:

      0 shell `cd harness && mix help | tail` shell_syntax     step 1
      1 shell `mix help`                       ok              step 2
      2 shell `git status`                     ok              step 3
      3 shell `ls nope`                        not_a_directory step 4
      4 run   fs.ls                            run_contract    step 5
      5 run   fs.ls                            ok observation  step 6
      6 run   mix.format                       ok effect       step 7
      7 shell `mix format lib/x.ex` (cwd harness) ok           step 8
  """

  use ExUnit.Case, async: true

  alias Harness.Bench.CallLevel
  alias Harness.Bench.CallLevel.Report

  test "arguments wrapped under input are read like flat arguments" do
    flat =
      CallLevel.call(
        raw("shell", %{"command" => "git status"}, %{"ok" => true, "result" => %{}}, 1),
        0
      )

    wrapped =
      CallLevel.call(
        raw(
          "shell",
          %{"input" => %{"command" => "git status"}},
          %{"ok" => true, "result" => %{}},
          1
        ),
        0
      )

    assert wrapped.key == flat.key
    assert wrapped.family == :exec
    assert wrapped.effect? == flat.effect?
  end

  # --- builders -----------------------------------------------------------------

  defp body(map, bytes) do
    json = Jason.encode!(Map.put(map, "pad", ""))
    need = bytes - byte_size(json)
    true = need >= 0
    Jason.encode!(Map.put(map, "pad", String.duplicate("x", need)))
  end

  defp raw(tool, args, result, step, bytes \\ 100) do
    %{
      tool: tool,
      args: Jason.encode!(args),
      result: body(result, bytes),
      duration_ms: 100,
      step: step
    }
  end

  defp edit(path, :ok, step),
    do:
      raw(
        "apply_edit",
        %{"path" => path},
        %{"ok" => true, "result" => %{"mechanism" => "text"}},
        step
      )

  defp edit(path, {:error, class}, step),
    do: raw("apply_edit", %{"path" => path}, %{"ok" => false, "error" => "#{class}: nope"}, step)

  defp grep(step), do: raw("grep", %{"pattern" => "x"}, %{"ok" => true, "result" => %{}}, step)

  defp shell(command, outcome, step, cwd \\ ".")

  defp shell(command, :ok, step, cwd),
    do:
      raw(
        "shell",
        %{"command" => command},
        %{"ok" => true, "result" => %{"command" => command, "cwd" => cwd, "exit_status" => 0}},
        step,
        200
      )

  defp shell(command, {:error, class}, step, _cwd),
    do:
      raw(
        "shell",
        %{"command" => command},
        %{"ok" => false, "error" => "#{class}: nope"},
        step,
        200
      )

  defp run(verb, :ok, effect_class, step),
    do:
      raw(
        "run",
        %{"verb" => verb, "params" => %{}},
        %{
          "ok" => true,
          "result" => %{"verb" => verb, "effect_class" => effect_class, "exit_status" => 0}
        },
        step,
        200
      )

  defp run(verb, :refused, step),
    do:
      raw(
        "run",
        %{"verb" => verb, "params" => %{}},
        %{"ok" => false, "error" => "run_contract: nope"},
        step,
        200
      )

  defp model(status, started_at, duration_s, opts \\ []) do
    %{
      status: status,
      started_at: started_at,
      duration_us: duration_s && round(duration_s * 1_000_000),
      stalled: opts[:stalled] || false,
      attempt: 1
    }
  end

  defp run_a do
    %{
      run_key: "bench-a-1",
      resolved: true,
      wall_ms: 600_000,
      calls: [
        edit("p1", {:error, "apply_edit_route"}, 1),
        edit("p1", :ok, 2),
        edit("p2", {:error, "stale_file"}, 3),
        grep(4),
        edit("p2", {:error, "no_match"}, 4),
        edit("p2", :ok, 5),
        edit("p3", {:error, "stale_file"}, 6),
        edit("p4", :ok, 7),
        edit("p5", {:error, "stale_file"}, 8),
        edit("p5", {:error, "stale_file"}, 8)
      ],
      model: [
        model("completed", 0.0, 2.0),
        model("completed", 10.0, 70.0),
        model("streaming", 100.0, nil),
        model("completed", 400.0, 1.0),
        model("failed", 500.0, 60.0, stalled: true)
      ]
    }
  end

  defp run_b do
    %{
      run_key: "bench-b-2",
      resolved: false,
      wall_ms: 100_000,
      calls: [
        shell("cd harness && mix help 2>&1 | tail -40", {:error, "shell_syntax"}, 1),
        shell("mix help", :ok, 2),
        shell("git status", :ok, 3),
        shell("ls nope", {:error, "not_a_directory"}, 4),
        run("fs.ls", :refused, 5),
        run("fs.ls", :ok, "observation", 6),
        run("mix.format", :ok, "effect", 7),
        shell("mix format lib/x.ex", :ok, 8, "harness")
      ],
      model: [model("streaming", 0.0, nil)]
    }
  end

  # --- (a) refusals, (b) wasted calls, (c) calls and tokens per success -----------

  test "the edit family: errors, route rejections and what the retry rule counts" do
    edit = CallLevel.arm([run_a()]).families.edit

    # 9 apply_edit calls (the grep is not one); errors at idx 0 2 4 6 8 9
    assert edit.calls == 9
    assert {edit.error_rate.k, edit.error_rate.n} == {6, 9}
    # one route rejection: idx 0 (the others fail after the route: stale_file, no_match)
    assert {edit.refusal_rate.k, edit.refusal_rate.n} == {1, 9}

    # retried (a later call of the same path, a later step, within 5 calls): idx 0 by 1; idx 2 by 4
    # (step 4 > 3, 2 calls on); idx 4 by 5. NOT idx 6 (nothing follows on p3) and NOT idx 8 or 9:
    # each other's only successor is the same-step sibling
    assert {edit.wasted_rate.k, edit.wasted_rate.n} == {3, 9}
    assert edit.abandoned == 3
  end

  test "extra calls per successful intent: episodes close on the first success" do
    edit = CallLevel.arm([run_a()]).families.edit

    # successes at idx 1, 5, 7. p1: [F, S] extra 1. p2: [F, F, S] extra 2. p4: [S] extra 0.
    assert edit.successes == 3
    assert {edit.extra_per_success.sum, edit.extra_per_success.den} == {3, 3}
    assert edit.extra_per_success.point == 1.0
    # the two intents that needed a retry: 3 extra calls over 2 intents
    assert {edit.extra_per_recovered.sum, edit.extra_per_recovered.den} == {3, 2}
    assert edit.extra_per_recovered.point == 1.5
  end

  test "calls and result tokens per successful edit count every call of the family" do
    edit = CallLevel.arm([run_a()]).families.edit

    # 9 calls over 3 successes; 100-byte results are 25 tokens each: 9 * 25 = 225 over 3
    assert edit.calls_per_success.point == 3.0
    assert {edit.tokens_per_success.sum, edit.tokens_per_success.den} == {225, 3}
    assert edit.tokens_per_success.point == 75.0
  end

  test "the exec family: fence and contract refusals are refusals, a failed cd is only an error" do
    exec = CallLevel.arm([run_b()]).families.exec

    assert exec.calls == 8
    # errors: idx 0 (shell_syntax), 3 (not_a_directory), 4 (run_contract)
    assert {exec.error_rate.k, exec.error_rate.n} == {3, 8}
    # refusals: idx 0 and 4; not_a_directory is the tool's own error
    assert {exec.refusal_rate.k, exec.refusal_rate.n} == {2, 8}
  end

  test "shell intents are the command head, run intents the verb" do
    exec = CallLevel.arm([run_b()]).families.exec

    # idx 0 `cd harness && mix help | tail` is the head `mix help`, retried by idx 1 (step 2);
    # idx 4 fs.ls is retried by idx 5; idx 3 `ls` has no successor
    assert {exec.wasted_rate.k, exec.wasted_rate.n} == {2, 8}
    assert exec.abandoned == 1
    # successes at idx 1, 2, 5, 6, 7: 5 episodes, the two recovered ones cost 1 extra each
    assert exec.successes == 5
    assert {exec.extra_per_success.sum, exec.extra_per_success.den} == {2, 5}
    assert {exec.extra_per_recovered.sum, exec.extra_per_recovered.den} == {2, 2}
  end

  test "effect-class executions: run says so, a shell command is classified by the catalog's projection" do
    exec = CallLevel.arm([run_b()]).families.exec

    # idx 6 (run mix.format, effect) and idx 7 (`mix format lib/x.ex` at harness/ projects to mix.format);
    # `mix help` projects to nothing and fs.ls is an observation
    assert exec.effects == 2
    # 8 calls of 50 tokens (200 bytes) = 400 tokens over 2 effect executions
    assert exec.calls_per_effect.point == 4.0
    assert {exec.tokens_per_effect.sum, exec.tokens_per_effect.den} == {400, 2}
    assert exec.tokens_per_success.point == 80.0
  end

  test "a success beyond the window is a new intent, not the retry of the earlier failure" do
    run = %{
      run_key: "bench-c-3",
      resolved: nil,
      wall_ms: nil,
      model: [],
      calls:
        [edit("p1", {:error, "stale_file"}, 1)] ++
          Enum.map(1..6, fn i -> grep(1 + i) end) ++ [edit("p1", :ok, 8)]
    }

    edit = CallLevel.arm([run]).families.edit

    # the success is 7 calls after the failure: outside the window of 5, so it is a new intent
    assert edit.wasted_rate.k == 0
    assert edit.abandoned == 1
    assert {edit.extra_per_success.sum, edit.extra_per_success.den} == {0, 1}
    # a wider window reads it as the retry
    wide = CallLevel.arm([run], window: 8).families.edit
    assert wide.wasted_rate.k == 1
    assert {wide.extra_per_success.sum, wide.extra_per_success.den} == {1, 1}
  end

  test "an arm with no calls of a family reports no rates, not zeros" do
    exec = CallLevel.arm([run_a()]).families.exec

    assert exec.calls == 0
    assert exec.error_rate.point == nil and exec.error_rate.n == 0
    assert exec.calls_per_success.point == nil
  end

  # --- (d) left shift ---------------------------------------------------------------

  test "left shift: apply_edit and run decisions resolved at a deterministic point over every tool call" do
    ls = CallLevel.arm([run_a(), run_b()]).left_shift

    # run A: 9 apply_edit rows; the route rejection (idx 0) is the discretion fallback, the other 8
    # (ok or failed after the route) are deterministic; 10 tool calls.
    # run B: 3 run rows; the refusal (idx 4) is a fallback, idx 5 and 6 are deterministic; 8 tool calls.
    assert {ls.k, ls.n} == {10, 18}
    assert_in_delta ls.point, 10 / 18, 1.0e-9
    assert ls.clusters == [{8, 10}, {2, 8}]
  end

  # --- (e) stalls and the wall split --------------------------------------------------

  test "model attempts: stalled and slow shares, and the wall split" do
    t = CallLevel.arm([run_a(), run_b()]).time

    # run A rows: 2 s ok, 70 s ok (slow), streaming at t=100 with the next row at t=400, 1 s ok,
    # a 60 s attempt the guard cut (stalled). Run B: one row that never finished and has no successor.
    assert t.attempts == 6
    assert t.stalled == 3
    assert t.slow == 1
    assert t.open_stalls == 1
    assert {t.stalled_share.k, t.stalled_share.n} == {3, 6}

    # wall (both runs timed): 600 + 100 = 700 s. model wait 2 + 70 + 1 = 73 s. stall wait: 300 s
    # (100 -> 400) + the 60 s cut attempt = 360 s; run B's open stall costs nothing it can price.
    # tool wait: 10 calls of 100 ms in A + 8 in B = 1.8 s.
    assert t.timed_runs == 2
    # two runs of 600 s and 100 s
    assert t.wall_per_run.point == 350.0
    assert_in_delta t.wall_s, 700.0, 1.0e-9
    assert_in_delta t.model_s, 73.0, 1.0e-9
    assert_in_delta t.stall_s, 360.0, 1.0e-9
    assert_in_delta t.tool_s, 1.8, 1.0e-9
    assert_in_delta t.stall_share.point, 360 / 700, 1.0e-9
  end

  test "a call in flight at the run's deadline is clipped to the wall" do
    # wall 100 s from the first call's start: the 150 s call counts 100 s; the streaming row that
    # the next call (started at t = 130) follows would have cost 120 s, clipped to 100 - 10 = 90 s
    run = %{
      run_key: "bench-d-4",
      resolved: nil,
      wall_ms: 100_000,
      calls: [],
      model: [
        model("completed", 0.0, 150.0),
        model("streaming", 10.0, nil),
        model("completed", 130.0, 5.0)
      ]
    }

    t = CallLevel.arm([run]).time
    assert_in_delta t.model_s, 100.0, 1.0e-9
    assert_in_delta t.stall_s, 90.0, 1.0e-9
  end

  test "an untimed run counts in the attempt shares but not in the wall split" do
    run = %{run_a() | wall_ms: nil}
    t = CallLevel.arm([run]).time

    assert t.timed_runs == 0
    assert t.attempts == 5
    assert t.stall_share.point == nil
  end

  test "per run: calls by what they are for, model attempts and result tokens, pooled over runs" do
    p = CallLevel.arm([run_a(), run_b()]).per_run

    # run A: 9 apply_edit + 1 grep; run B: 8 exec calls. Model attempts: A 5, B 1. Tokens: A 250, B 400.
    assert p.calls.point == 9.0
    assert p.edit.point == 4.5
    assert p.exec.point == 4.0
    assert p.observe.point == 0.5
    assert p.test.point == 0.0
    assert p.attempts.point == 3.0
    assert p.tokens.point == 325.0
    assert {p.calls.sum, p.calls.den} == {18, 2}
  end

  # --- (f) tokens per resolved ticket ----------------------------------------------------

  test "result tokens: the arm's total over its resolved tickets, and the split by outcome" do
    tokens = CallLevel.arm([run_a(), run_b()]).tokens

    # A: 10 calls * 25 = 250 tokens (resolved). B: 8 * 50 = 400 tokens (not resolved)
    assert tokens.total == 650
    assert tokens.resolved_runs == 1
    assert tokens.per_resolved == 650.0
    assert tokens.per_resolved_run == 250.0
    assert tokens.per_unresolved_run == 400.0
  end

  # --- comparing arms -----------------------------------------------------------------------

  test "compare: the difference of runs that never vary has a zero-width interval and excludes zero" do
    clean = fn -> %{run_a() | calls: [edit("p1", :ok, 1), edit("p2", :ok, 2)]} end

    bad = fn ->
      %{run_a() | calls: [edit("p1", {:error, "stale_file"}, 1), edit("p1", :ok, 2)]}
    end

    rows =
      CallLevel.compare(
        CallLevel.arm([bad.(), %{bad.() | run_key: "b2"}]),
        CallLevel.arm([clean.(), %{clean.() | run_key: "c2"}]),
        iterations: 200
      )

    row = Enum.find(rows, &(&1.name == "edit error rate"))
    # base: 1 error in 2 calls per run; test: none
    assert row.base == 0.5 and row.test == 0.0
    assert row.diff == -0.5 and row.lo == -0.5 and row.hi == -0.5
    assert row.excludes_zero?

    # the exec family has no calls in either arm: no difference to report
    assert %{diff: nil, excludes_zero?: false} = Enum.find(rows, &(&1.name == "exec error rate"))
  end

  # --- the report -------------------------------------------------------------------------------

  test "the report prints the counts the instruments hold" do
    text =
      Report.arm(%{id: "synthetic", model: "m", host: "h"}, CallLevel.arm([run_a(), run_b()]))

    assert text =~ "runs 2 (resolved 1 of 2 with a cell), tool calls 18"
    assert text =~ "6/9 = 66.7%"
    assert text =~ "10/18 = 55.6%"
    assert text =~ "model attempts     6: stalled 3/6 = 50.0%"
  end

  # --- hand-check samples -------------------------------------------------------------------------

  test "samples name the call and what the instrument made of it" do
    [line] = CallLevel.samples([run_a()], :left_shift, 1)
    assert line =~ "bench-a-1 call "
    assert line =~ "-> apply_edit.route" or line =~ "-> discretion.fallback"

    retried = CallLevel.samples([run_a()], :retried, 10)
    # exactly the three retried errors (idx 0, 2, 4)
    assert length(retried) == 3
    assert Enum.all?(retried, &(&1 =~ "retried by call"))
  end

  test "noise: arms of one interface are compared pairwise and a flagged pair is a false alarm" do
    steady = fn key, errors ->
      %{
        run_a()
        | run_key: key,
          calls:
            for(
              i <- 1..4,
              do: edit("p#{i}", if(i <= errors, do: {:error, "stale_file"}, else: :ok), i)
            )
      }
    end

    a = CallLevel.arm([steady.("a1", 0), steady.("a2", 0)], iterations: 100)
    b = CallLevel.arm([steady.("b1", 2), steady.("b2", 2)], iterations: 100)
    c = CallLevel.arm([steady.("c1", 0), steady.("c2", 0)], iterations: 100)

    rows = CallLevel.noise([{"a", a}, {"b", b}, {"c", c}], iterations: 100)
    err = Enum.find(rows, &(&1.name == "edit error rate"))

    # pairs: a-b (0 vs 0.5: zero-variance runs, flagged), a-c (identical, not), b-c (flagged)
    assert err.pairs == 3
    assert err.flagged == 2
  end

  test "the shell head drops a leading cd, env words, and keeps git/mix subcommands" do
    assert CallLevel.shell_head("cd harness && mix format --check-formatted lib/a.ex") ==
             "mix format"

    assert CallLevel.shell_head("MIX_ENV=test mix ecto.migrate") == "mix ecto.migrate"
    assert CallLevel.shell_head("git status --short") == "git status"
    assert CallLevel.shell_head("grep -rn foo lib") == "grep"
    assert CallLevel.shell_head(nil) == ""
    # unbalanced quotes (a command that ran into the next JSON field) still name the head
    assert CallLevel.shell_head(~S|cd harness && mix deps 2>&1 \| grep -i "ash|) == "mix deps"
    assert CallLevel.shell_head(~S|git diff --stat", "timeout": 30}|) == "git diff"
  end
end
