defmodule Harness.Loop.RerunProgress do
  @moduledoc """
  Whether a run's repeated failing test is a loop or progress.

  The package's `rerun_failing` guard (`AshAgent.Loop.Guards`) fails a run when its tail holds four
  consecutive failing runs of one test call with identical arguments and no successful edit-class
  call between them. It compares nothing about the OUTPUT: a model that edits, reruns and meets a
  different error each time is killed by the same count as one that reruns an unchanged failure.
  A study of recorded kills (24, reconstructed from the private line's run journals, not repeatable from this repository) found that all 24 changed the failing
  set or the output between the chain's reruns, and all 24 had successful `apply_edit` calls
  between them (`apply_edit` was not in the guard's edit class; `Harness.Loop.ToolClasses` now derives
  that class from the tool declarations, so those chains no longer reach the guard at all).

  `stalled?/2` is the progress-aware reading, pure over the conversation (ReqLLM messages, atom- or
  string-keyed, as `AshAgent.Loop.Guards` reads them): the trailing chain of failing identical test
  calls (the guard's own chain, with the host's tool classes) holds at least `n` reruns AND the last `n`
  of them have the SAME signature, the failing-test set and a digest of the output with run-to-run noise
  and line numbers removed. Anything else, a failure that moved, is progress.

  `Harness.AgentRuntime.prepare_messages/2` uses it only under `config :harness, :rerun_guard`
  `:progress` (`HARNESS_RERUN_GUARD=progress`; default unset, the package's guard unchanged): a
  `rerun_failing` verdict is then upheld only when the chain is stalled. What the switch adds beyond the
  edit class is the chains a non-edit workspace change (`shell`, `run`) sits in: the guard cannot tell
  that call changed anything, the signature can tell the failure moved.
  """

  alias Harness.Loop.ResultShape

  @test ~w(test run_tests)
  # the package's own edit names (`AshAgent.Loop.Guards`); the host's come from its tool declarations
  @edit ~w(edit write edit_file write_file)

  @noise [
    {~r/Finished in [\d.]+ \w+/, "Finished"},
    {~r/(Running ExUnit with )?[Ss]eed:? ?\d+/, "seed"},
    {~r/Randomized with seed \d+/, "seed"},
    {~r/#PID<[\d.]+>/, "#PID"},
    {~r/#Reference<[\d.]+>/, "#Ref"},
    {~r/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/, "UUID"},
    {~r/\d{4}-\d\d-\d\d[T ]\d\d:\d\d:\d\d(\.\d+)?Z?/, "TS"},
    {~r/\b\d+(\.\d+)?\s?(ms|µs|us|seconds?|s)\b/u, "DUR"},
    {~r/\b\d{9,}\b/, "BIGNUM"},
    # line numbers: an edit that shifts a file moves every reference, the failure is the same
    {~r/(:\d+(:\d+)?)|("line"\s*:\s*\d+)|(line \d+)/, ""}
  ]

  @doc """
  True iff the trailing chain of failing identical test calls has at least `n` reruns (default 4, the
  package's fail threshold) and the last `n` carry one signature.
  """
  @spec stalled?([map()], pos_integer()) :: boolean()
  def stalled?(messages, n \\ 4) when is_list(messages) do
    case chain(messages) do
      chain when length(chain) >= n ->
        chain |> Enum.take(-n) |> Enum.map(&signature(&1.result)) |> Enum.uniq() |> length() == 1

      _ ->
        false
    end
  end

  @doc "The failing-set-and-digest signature of a test result's text."
  @spec signature(String.t() | nil) :: {[{String.t(), String.t()}], String.t()}
  def signature(text) when is_binary(text) do
    {failing_set(text), digest(text)}
  end

  def signature(_), do: {[], digest("")}

  # --- the chain (the package's rule, the host's tool classes) -------------------------------------

  defp chain(messages) do
    calls = calls(messages)

    tail =
      calls
      |> Enum.reverse()
      |> Enum.take_while(&(not edited?(&1)))
      |> Enum.reverse()
      |> Enum.filter(&(&1.class == :test))

    case Enum.reverse(tail) do
      [%{failed?: true} = last | _] = reversed ->
        reversed
        |> Enum.take_while(&(&1.key == last.key and &1.failed?))
        |> Enum.reverse()

      _ ->
        []
    end
  end

  defp edited?(call), do: call.class == :edit and not call.failed?

  defp calls(messages) do
    results =
      for %{role: :tool} = m <- messages, into: %{}, do: {Map.get(m, :tool_call_id), text(m)}

    edits = @edit ++ Harness.Loop.ToolClasses.edit_tools()

    for %{role: :assistant} = m <- messages, call <- List.wrap(Map.get(m, :tool_calls)) do
      {id, name, args} = call_parts(call)
      result = Map.get(results, id)

      %{
        key: {name, normalize_args(args)},
        class: class(name, edits),
        result: result,
        failed?: is_binary(result) and ResultShape.failed?(name, result)
      }
    end
  end

  defp call_parts(%{id: id, function: %{name: name, arguments: args}}), do: {id, name, args || ""}

  defp call_parts(%{"id" => id, "function" => %{"name" => n, "arguments" => a}}),
    do: {id, n, a || ""}

  defp call_parts(%{id: id, name: name} = c), do: {id, name, Map.get(c, :arguments, "")}
  defp call_parts(_), do: {nil, "unknown", ""}

  defp class(name, edits) do
    base = name |> to_string() |> String.split("__") |> List.last()

    cond do
      base in edits -> :edit
      base in @test -> :test
      true -> :other
    end
  end

  defp normalize_args(args) do
    case Harness.ToolArgs.decode(args) do
      %{} = map when map != %{} -> Harness.ToolArgs.unwrap(map)
      _ -> if is_binary(args), do: String.trim(args), else: args
    end
  end

  defp text(%{content: content}) when is_binary(content), do: content

  defp text(%{content: parts}) when is_list(parts) do
    Enum.map_join(parts, fn
      %{text: t} when is_binary(t) -> t
      t when is_binary(t) -> t
      _ -> ""
    end)
  end

  defp text(_), do: ""

  # --- the signature ---------------------------------------------------------------------------

  defp failing_set(text) do
    case ResultShape.body(text) do
      %{"result" => %{"failures" => failures}} when is_list(failures) and failures != [] ->
        failures
        |> Enum.map(fn f -> {to_string(f["module"]), to_string(f["test"])} end)
        |> Enum.uniq()
        |> Enum.sort()

      _ ->
        []
    end
  end

  defp digest(text) do
    @noise
    |> Enum.reduce(text, fn {rx, rep}, acc -> Regex.replace(rx, acc, rep) end)
    |> then(&:crypto.hash(:sha, &1))
    |> Base.encode16(case: :lower)
  end
end
