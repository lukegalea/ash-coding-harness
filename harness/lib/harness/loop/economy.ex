defmodule Harness.Loop.Economy do
  @moduledoc """
  The economy section of the coder profiles' instructions. A comparison workbench won an A/B on
  loop discipline, not tool count: its prompt asks for batched calls, partial reads and one narrow verification.
  This is the harness's version of that discipline, versioned here so a
  change to it is a reviewable diff and its version travels with the agent
  version's instructions.
  """

  @version "economy-1"
  @version_2 "economy-2"
  @verify_line "- Verify once, narrowly: after your last edit, run the test file (or file:line) that covers your change. Run the whole suite only if the task asks for it."
  @stop_line "- Stop when the task is done: give your answer with what you changed and how you verified it."

  @doc """
  The version label the prompt carries. `config :harness, :economy` (runtime.exs reads
  `HARNESS_ECONOMY`) selects the variant: unset is economy-1 (the default,
  unchanged); `"2"` is economy-2, economy-1 less its two stopping lines ("Verify once,
  narrowly" and "Stop when the task is done").
  """
  def version, do: if(variant() == :two, do: @version_2, else: @version)

  @doc "The section appended to the coder instructions."
  def prompt do
    lines =
      [
        "- Plan first: decide which files and symbols you need, then fetch them. Make independent calls together in one turn.",
        "- Search before you read: use a search or Ash introspection tool to find the place, then read only the lines around it. Do not list whole trees; pass a directory prefix.",
        "- Never re-read a file to confirm an edit: the edit's result already shows what changed.",
        "- Do not repeat a call with the same arguments: its result will not change.",
        "- A truncated result names a handle (tc:<id>): read more of it with handle_peek or search it with handle_grep instead of re-running the tool.",
        @verify_line,
        "- When a test fails, read its report (test, file:line, message) and fix the cause. Do not re-run it unchanged, and do not add IO.inspect, dbg or IO.puts to find out what happened.",
        "- Use memory_search for what earlier runs learned about this repository before re-deriving it.",
        @stop_line
      ]
      |> Enum.reject(&(variant() == :two and &1 in [@verify_line, @stop_line]))

    "\nHow to work economically (#{version()}):\n" <> Enum.map_join(lines, &(&1 <> "\n"))
  end

  defp variant do
    case Application.get_env(:harness, :economy) do
      nil ->
        :one

      v when v in ["1", 1] ->
        :one

      v when v in ["2", 2] ->
        :two

      other ->
        raise ArgumentError,
              "unknown :economy variant #{inspect(other)} (HARNESS_ECONOMY: 1 or 2)"
    end
  end
end
