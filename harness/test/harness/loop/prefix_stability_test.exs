defmodule Harness.Loop.PrefixStabilityTest do
  @moduledoc """
  The harness-side prompt-cache invariant: what the model server
  is sent on step N+1 starts with, byte for byte, what it was sent on step N.
  A server with prefix caching (the local serve does) re-reads only the
  suffix after the first differing byte; a rewrite earlier in the conversation
  re-prefills everything behind it at the server's prefill rate (~350 tokens/s
  on the local 27B).

  The test drives the real pre-model path (`Harness.AgentRuntime.prepare_messages/2`,
  `Harness.Loop.Context.prepare/3`) over a fixture run and renders each call
  the way the OpenAI-compatible request layer does (`ReqLLM`'s chat body, JSON
  encoded). Two kinds of difference are allowed between consecutive renders and
  nothing else: the steering note the package appends as the LAST message of a
  call (never recorded, so the next call simply lacks it), and — only when the
  window is tight enough for `AshAgent.Loop.Fold` to engage — the fold's block
  boundary, once per `block` tool results.
  """
  use ExUnit.Case, async: false

  alias ReqLLM.Message.ContentPart

  @run_id "00000000-0000-4000-8000-0000000000aa"

  setup do
    loop = Application.get_env(:harness, :loop)
    replay = Application.get_env(:harness, :reasoning_replay)

    on_exit(fn ->
      Application.put_env(:harness, :reasoning_replay, replay)

      if loop,
        do: Application.put_env(:harness, :loop, loop),
        else: Application.delete_env(:harness, :loop)
    end)

    Process.whereis(Harness.Loop.Verdicts) || start_supervised!(Harness.Loop.Verdicts)
    :ok
  end

  # --- the fixture run ----------------------------------------------------------

  # One step of the run: an assistant turn (reasoning, text, one tool call) and the
  # tool's result, the shape the journal reconstructs (`AshAgent.Run.Journal.messages/2`).
  defp turn(i, tool, result_chars) do
    args = Jason.encode!(%{"input" => %{"path" => "lib/file_#{i}.ex", "limit" => 200}})

    assistant = %ReqLLM.Message{
      role: :assistant,
      content: [
        ContentPart.thinking("Reasoning for step #{i}: look at file #{i}, then decide."),
        ContentPart.text("Step #{i}: calling #{tool}.")
      ],
      tool_calls: [ReqLLM.ToolCall.new("call_#{i}", tool, args)],
      metadata: %{response_id: "chatcmpl-#{i}"}
    }

    body = Jason.encode!(%{"value" => String.duplicate("line #{i}\n", div(result_chars, 8))})
    [assistant, ReqLLM.Context.tool_result("call_#{i}", body)]
  end

  # The journal's conversation after `steps` steps: the instructions, the task, the turns.
  defp conversation(plan, steps) do
    head = [
      ReqLLM.Context.system("You are the Ash harness agent. Work in the workspace."),
      ReqLLM.Context.user("Fix the failing test in lib/file_3.ex.")
    ]

    head ++ (plan |> Enum.take(steps) |> Enum.with_index(1) |> Enum.flat_map(&expand/1))
  end

  defp expand({{tool, chars}, i}), do: turn(i, tool, chars)

  # 12 reads, an edit, then reads again with no edit: the guards steer from the 15th read
  # on (`AshAgent.Loop.Guards`), so the later calls carry a trailing steering note.
  defp steering_plan do
    reads = List.duplicate({"repo_file_read_file", 600}, 12)
    edit = [{"ash_edit", 200}]
    more = List.duplicate({"repo_file_read_file", 600}, 20)
    reads ++ edit ++ more
  end

  # What the model server is sent for the call after `steps` steps.
  defp render(plan, steps, run_id \\ @run_id) do
    {:ok, prepared} = Harness.AgentRuntime.prepare_messages(nil, conversation(plan, steps))
    prepared = Harness.Loop.Context.prepare(prepared, nil, "run:#{run_id}:#{steps}")

    body =
      ReqLLM.Providers.OpenAI.ChatAPI.Request.build_body(
        ReqLLM.Context.new(prepared),
        "local-model",
        [stream: true],
        :chat
      )

    Enum.map(body[:messages] || body["messages"], &Jason.encode!/1)
  end

  defp steering?(json), do: String.contains?(json, "<steering>")

  # The one allowed difference: a steering note is the call's last message and only ever there.
  defp without_trailing_steering(rendered) do
    {init, [last]} = Enum.split(rendered, -1)

    assert Enum.all?(init, &(not steering?(&1))),
           "a steering note must be the last message of a call, never in the middle"

    if steering?(last), do: init, else: rendered
  end

  defp common_prefix(a, b) do
    a |> Enum.zip(b) |> Enum.take_while(fn {x, y} -> x == y end) |> length()
  end

  defp byte_prefix?(shorter, longer) do
    String.starts_with?(Enum.join(longer, ","), Enum.join(shorter, ","))
  end

  # --- the invariant ---------------------------------------------------------------

  test "every call's rendering is a byte-prefix of the next call's (steering note aside)" do
    plan = steering_plan()
    renders = for n <- 1..length(plan), do: render(plan, n)

    noted = Enum.count(renders, &steering?(List.last(&1)))
    assert noted > 0, "the fixture must exercise the steering note, or the test proves nothing"

    # A steering note sits only at the end of a call, never inside the history.
    Enum.each(renders, &without_trailing_steering/1)

    for {this, next} <- Enum.zip(renders, tl(renders)) do
      stable = without_trailing_steering(this)

      assert common_prefix(stable, next) == length(stable),
             "call with #{length(this)} messages is not a message-level prefix of the next call"

      assert byte_prefix?(stable, next)
    end
  end

  # --- the system message and the project rules ------------------------------------

  test "the project rules join the system message once per run and never move" do
    # A run id of its own: the rules text is cached per run, from its first call on.
    run_id = Ecto.UUID.generate()
    Harness.Loop.Verdicts.rules(run_id, fn -> "<project-rules>R1</project-rules>" end)

    plan = steering_plan()
    first = render(plan, 1, run_id)
    # The workspace's AGENTS.md changes mid-run (the agent edited it): the run keeps its text.
    Harness.Loop.Verdicts.rules(run_id, fn -> "<project-rules>CHANGED</project-rules>" end)
    later = render(plan, 20, run_id)

    assert hd(first) == hd(later)
    assert hd(first) =~ "R1"
    refute hd(later) =~ "CHANGED"
  end

  # --- the fold: one deliberate, block-sized break --------------------------------

  test "the fold breaks the prefix only when its block grows, at the first newly folded result" do
    # A window small enough for the fold (60% of it) to engage within the fixture.
    # The window guard is off: this window is far under what the fixture holds, and the subject is the fold.
    Application.put_env(:harness, :loop, context_window: 14_000, window_guard: false)

    plan = List.duplicate({"repo_file_read_file", 4_000}, 30)

    # Steering notes may appear here too (the allowed trailing difference); the fold is the subject.
    renders = for n <- 1..length(plan), do: render(plan, n)

    folded = fn rendered ->
      Enum.count(rendered, &String.contains?(&1, "left out when the context"))
    end

    changes =
      for {this, next} <- Enum.zip(renders, tl(renders)) do
        stable = without_trailing_steering(this)
        kept = common_prefix(stable, next)
        {folded.(this), folded.(next), kept, length(stable)}
      end

    assert Enum.any?(changes, fn {a, b, _, _} -> b > a end),
           "the fold must engage in this fixture"

    for {before_count, after_count, kept, length_before} <- changes do
      if after_count == before_count do
        assert kept == length_before, "prefix broke although the fold did not move"
      else
        # The break starts at the first result the fold newly shortened.
        assert kept < length_before
        assert after_count - before_count == 8
      end
    end
  end

  # --- replayed reasoning ------------------------------------------------------------

  test "with the replay dropped no earlier turn's reasoning is sent, and the prefix still holds" do
    plan = steering_plan()

    reasoning? = fn rendered ->
      Enum.any?(rendered, &String.contains?(&1, "Reasoning for step"))
    end

    kept = for n <- [5, 20], do: render(plan, n)

    assert Enum.all?(kept, reasoning?),
           "the default must send the reasoning (the fixture's premise)"

    Application.put_env(:harness, :reasoning_replay, :drop)
    renders = for n <- 1..length(plan), do: render(plan, n)

    refute Enum.any?(renders, reasoning?)

    for {this, next} <- Enum.zip(renders, tl(renders)) do
      stable = without_trailing_steering(this)
      assert common_prefix(stable, next) == length(stable)
    end
  end

  test "keeping the latest turns' reasoning keeps n to 2n-1 turns of it and breaks the prefix once per n turns" do
    plan = steering_plan()
    Application.put_env(:harness, :reasoning_replay, {:keep, 4})

    reasoning_steps = fn rendered ->
      for json <- rendered,
          [_, i] <- [Regex.run(~r/Reasoning for step (\d+)/, json)],
          do: String.to_integer(i)
    end

    renders = for n <- 1..length(plan), do: render(plan, n)

    # The turns whose reasoning is sent: the last 4 to 7, never an older one.
    for {rendered, n} <- Enum.with_index(renders, 1) do
      kept = reasoning_steps.(rendered)
      assert length(kept) in min(n, 4)..min(n, 7)
      assert Enum.max(kept) == n
      assert Enum.min(kept) >= n - 7 + 1
    end

    # The prefix holds from call to call except where the cut moves (every 4th call).
    for {{this, next}, n} <- Enum.zip(renders, tl(renders)) |> Enum.with_index(1) do
      stable = without_trailing_steering(this)

      if rem(n + 1, 4) != 0 or n + 1 < 8 do
        assert common_prefix(stable, next) == length(stable), "prefix broke at call #{n + 1}"
      end
    end
  end
end
