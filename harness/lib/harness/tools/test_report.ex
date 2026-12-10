defmodule Harness.Tools.TestReport do
  @moduledoc """
  Reads a `mix test` run's output into what a model needs: summary counts
  and, per failure, the test, its location and its message.

  An early revision showed why: `run_tests` returned the raw output tail, which
  on this tree was all vendor compile warnings, so the model got no signal.
  A failure block is ExUnit's header (`  N) test NAME (Module)`), its
  location line (`     test/....exs:LINE`) and the indented lines under it
  up to the stacktrace. Compiler warnings never match a header, so they
  never count (the same rule as `Harness.Bench.Suite`).

  Both summary formats are read: Elixir 1.20's `Result: 113/114 passed`
  (+ `Failed: 1 test`, `, 9 skipped, 147 excluded`) and the classic
  `103 tests, 2 failures, 1 excluded`. When neither is present (the run
  did not reach the tests), the report carries `compile_error` when one is
  in the output, and a short tail of the output either way.
  """

  @max_failures 20
  @max_message_lines 14
  @tail_lines 30

  @type failure :: %{
          test: String.t(),
          module: String.t() | nil,
          file: String.t() | nil,
          line: pos_integer() | nil,
          message: String.t()
        }

  @doc """
  The report map: `passed`, `failed`, `total`, `skipped`, `excluded` (nil
  when the summary was not found), `failures` (at most #{@max_failures}),
  `failures_truncated` (count beyond the cap, when any), and `summary_found`.
  Adds `compile_error` and `tail` when no summary was found.
  """
  @spec parse(String.t()) :: map()
  def parse(output) when is_binary(output) do
    lines = String.split(output, ~r/\r?\n/)
    failures = failures(lines)
    summary = summary(output)

    report =
      Map.merge(summary, %{
        failures: Enum.take(failures, @max_failures),
        summary_found: summary.total != nil
      })

    report =
      if length(failures) > @max_failures,
        do: Map.put(report, :failures_truncated, length(failures) - @max_failures),
        else: report

    if report.summary_found do
      report
    else
      report
      |> Map.put(:compile_error, compile_error(lines))
      |> Map.put(
        :tail,
        lines |> Enum.reject(&(&1 == "")) |> Enum.take(-@tail_lines) |> Enum.join("\n")
      )
    end
  end

  # --- failures -------------------------------------------------------------

  @header ~r/^\s+\d+\) (?:test|doctest|property) (.*?)(?: \(([A-Z][\w.]*)\))?\s*$/
  @location ~r/^\s+((?:test|lib|apps)\/\S+?\.exs?):(\d+)\s*$/

  defp failures(lines), do: failures(lines, [])

  defp failures([], acc), do: Enum.reverse(acc)

  defp failures([line | rest], acc) do
    case Regex.run(@header, line) do
      [_, name | module] ->
        {block, rest} = Enum.split_while(rest, &block_line?/1)
        failures(rest, [failure(name, List.first(module), block) | acc])

      nil ->
        failures(rest, acc)
    end
  end

  # A block continues while lines are indented (or blank inside it) and no
  # new header starts.
  defp block_line?(line) do
    not Regex.match?(@header, line) and (line == "" or String.starts_with?(line, "     "))
  end

  defp failure(name, module, block) do
    {file, line_no, body} =
      case Enum.find_index(block, &Regex.match?(@location, &1)) do
        nil ->
          {nil, nil, block}

        i ->
          [_, file, n] = Regex.run(@location, Enum.at(block, i))
          {file, String.to_integer(n), Enum.drop(block, i + 1)}
      end

    message =
      body
      |> Enum.take_while(&(not String.match?(&1, ~r/^\s+stacktrace:\s*$/)))
      |> Enum.map(&String.trim_trailing/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.take(@max_message_lines)
      |> Enum.map_join("\n", &String.replace_prefix(&1, "     ", ""))

    %{test: name, module: module, file: file, line: line_no, message: message}
  end

  # --- summary --------------------------------------------------------------

  defp summary(output) do
    base = %{passed: nil, failed: nil, total: nil, skipped: 0, excluded: 0}

    cond do
      m = Regex.run(~r/^Result: (\d+)\/(\d+) passed(.*)$/m, output) ->
        [_, passed, total, rest] = m
        {passed, total} = {String.to_integer(passed), String.to_integer(total)}
        counts(base, rest) |> Map.merge(%{passed: passed, total: total, failed: total - passed})

      m = Regex.run(~r/^Result: (\d+) passed(.*)$/m, output) ->
        [_, passed, rest] = m
        passed = String.to_integer(passed)
        counts(base, rest) |> Map.merge(%{passed: passed, total: passed, failed: 0})

      m = Regex.run(~r/(\d+) tests?, (\d+) failures?(.*)$/m, output) ->
        [_, total, failed, rest] = m
        {total, failed} = {String.to_integer(total), String.to_integer(failed)}
        counts(base, rest) |> Map.merge(%{passed: total - failed, total: total, failed: failed})

      true ->
        base
    end
  end

  defp counts(base, rest) do
    base
    |> Map.put(:skipped, count(rest, "skipped"))
    |> Map.put(:excluded, count(rest, "excluded"))
  end

  defp count(text, word) do
    case Regex.run(~r/(\d+) #{word}/, text) do
      [_, n] -> String.to_integer(n)
      nil -> 0
    end
  end

  # --- no summary -----------------------------------------------------------

  # The first compile error's lines (`** (CompileError) ...` or
  # `error: ...` with its location), so a run that never reached the tests
  # says why.
  defp compile_error(lines) do
    case Enum.find_index(lines, &String.match?(&1, ~r/^\s*(\*\* \(\w*Error\)|error:)/)) do
      nil -> nil
      i -> lines |> Enum.drop(i) |> Enum.take(8) |> Enum.join("\n") |> String.trim()
    end
  end
end
