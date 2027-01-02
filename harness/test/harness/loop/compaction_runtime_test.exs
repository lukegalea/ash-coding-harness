defmodule Harness.Loop.CompactionRuntimeTest do
  # The wiring test mutates global application env, so it runs alone.
  use ExUnit.Case, async: false

  # -- helpers (mirrors of Harness.Loop.CompactionTest's fixtures) --------------

  defp system(text), do: %{role: :system, content: text}
  defp user(text), do: %{role: :user, content: text}
  defp assistant(text), do: %{role: :assistant, content: text}

  defp calls(pairs) do
    %{
      role: :assistant,
      content: "",
      tool_calls:
        Enum.map(pairs, fn {id, name} ->
          %{id: id, name: name, arguments: %{}}
        end)
    }
  end

  defp tool(id, text), do: %{role: :tool, tool_call_id: id, name: "read_file", content: text}

  defp ok_result(pad),
    do: Jason.encode!(%{value: Jason.encode!(%{ok: true, result: String.duplicate("x", pad)})})

  defp settled_conversation(turns, pad \\ 900) do
    [system("You are a coding harness.")]
    |> Enum.concat(
      Enum.flat_map(1..turns, fn n ->
        [
          user("turn #{n}"),
          calls([{"c#{n}", "read_file"}]),
          tool("c#{n}", ok_result(pad)),
          assistant("did #{n}")
        ]
      end)
    )
  end

  test "prepare_messages runs the log-only observation when the flag is on, and returns the loop's result unchanged" do
    # The window the runtime defaults to: the flag-off assert compares the harness's
    # own window guard, and the test registry's model window is small.
    loop = Application.get_env(:harness, :loop, [])
    Application.put_env(:harness, :loop, Keyword.put(loop, :context_window, 262_144))

    on_exit(fn ->
      Application.put_env(
        :harness,
        :loop,
        :harness |> Application.get_env(:loop, []) |> Keyword.delete(:context_window)
      )
    end)

    messages = settled_conversation(6)
    # flag off: no observation, and the loop's own result comes back unchanged
    assert Harness.AgentRuntime.prepare_messages(:run, messages) ==
             AshAgent.Loop.prepare_messages(messages,
               context_window: Harness.AgentRuntime.context_window()
             )

    ref = make_ref()

    :ok =
      :telemetry.attach(
        "compaction-runtime-test",
        [:harness, :loop, :compaction],
        &__MODULE__.on_event/4,
        {:tag, self(), ref}
      )

    on_exit(fn -> :telemetry.detach("compaction-runtime-test") end)

    Application.put_env(
      :harness,
      :loop,
      Application.get_env(:harness, :loop, [])
      |> Keyword.put(:compaction, enabled: true, min_span: 1)
      |> Keyword.put(:context_window, 1_000)
      |> Keyword.put(:window_guard, false)
    )

    on_exit(fn ->
      Application.put_env(
        :harness,
        :loop,
        :harness
        |> Application.get_env(:loop, [])
        |> Keyword.delete(:compaction)
        |> Keyword.delete(:context_window)
        |> Keyword.delete(:window_guard)
      )
    end)

    # the observation is best-effort: the messages come back exactly as the
    # loop prepares them, whatever the observer saw
    assert Harness.AgentRuntime.prepare_messages(:run, messages) ==
             AshAgent.Loop.prepare_messages(messages, context_window: 1_000)

    assert_receive {:compaction, ^ref, %{span_tokens: tokens}, meta}, 1_000
    assert is_float(tokens) and meta.boundary >= 0
  after
    Application.put_env(
      :harness,
      :loop,
      :harness
      |> Application.get_env(:loop, [])
      |> Keyword.delete(:compaction)
    )
  end

  def on_event(_event, measurements, metadata, {:tag, pid, ref}),
    do: send(pid, {:compaction, ref, measurements, metadata})
end
