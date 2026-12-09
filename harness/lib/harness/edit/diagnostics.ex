defmodule Harness.Edit.Diagnostics do
  @moduledoc """
  Separates the diagnostics an edit introduced from the tree's standing
  noise.

  A `mix ash_agent.edit` boot compiles the project first, and on this tree
  that prints the vendor's optional-dependency warnings
  (`AshDecisions.* is undefined`, `AshBpmn.* is undefined`, from
  ash_agent_tools' integrations whose libraries the harness does not
  depend on) plus any warning located in `deps/` or `vendor/`. The only
  `ash_edit` (r2) came back as a stderr tail made entirely of those, which
  hid the task's own JSON error. This module drops that baseline and keeps
  everything else, errors always.
  """

  @header ~r/^\s*(warning|error):/
  @baseline_message ~r/\b(AshDecisions|AshBpmn)\.[\w.]+(\/\d+)? is undefined|module (AshDecisions|AshBpmn)\.[\w.]+ is not available/
  @baseline_location ~r/└─ (\S*\/)?(deps|vendor)\//
  @noise ~r/^(Compiling \d+ files? \(|Generated \w+ app|==> \w+\s*$)/

  @doc """
  The diagnostics in `output` that are not baseline, as one string
  (`""` when nothing is left). Error blocks are always kept.
  """
  @spec new_only(String.t()) :: String.t()
  def new_only(output) when is_binary(output) do
    output
    |> String.split(~r/\r?\n/)
    |> blocks()
    |> Enum.reject(&baseline?/1)
    |> Enum.map_join("\n", &Enum.join(&1, "\n"))
    |> String.trim()
  end

  # Each diagnostic header starts a block; lines before any header, and
  # bare noise lines, are blocks of their own.
  defp blocks(lines) do
    lines
    |> Enum.reduce([], fn line, acc ->
      cond do
        Regex.match?(@header, line) -> [[line] | acc]
        acc != [] and in_block?(hd(acc), line) -> [hd(acc) ++ [line] | tl(acc)]
        true -> [[line] | acc]
      end
    end)
    |> Enum.reverse()
  end

  # A diagnostic's continuation lines are indented or blank.
  defp in_block?([first | _], line) do
    Regex.match?(@header, first) and (line == "" or String.match?(line, ~r/^\s/))
  end

  defp baseline?([first | _] = block) do
    text = Enum.join(block, "\n")

    cond do
      String.trim(text) == "" -> true
      Regex.match?(~r/^\s*error:/, first) -> false
      Regex.match?(@noise, first) -> true
      Regex.match?(@baseline_message, text) -> true
      Regex.match?(@baseline_location, text) -> true
      true -> false
    end
  end
end
