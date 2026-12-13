defmodule Harness.Loop.EditPolicy do
  @moduledoc """
  The dynamic structured-edit steering note (landed default ON after a
  three-arm fire, then default OFF after its confirmation fire did not
  reproduce the win).

  An earlier draw measured the static kind of steering: the seed instructions have
  named `edit_symbol` first from the start, and the bench model still made
  614 plain `edit` calls and 0 structured ones. This module is the dynamic
  kind: when the model's most recent tool turn made a function-level-or-
  larger plain `edit` on an Elixir (or Markdown) file, the *next* model call
  gets a one-line note that names that exact file and line count at the
  moment the model can act on it. `config :harness, :edit_policy`
  (`runtime.exs` reads `HARNESS_EDIT_POLICY`, on by default outside test;
  `HARNESS_EDIT_POLICY=0` turns it off) gates it;
  `Harness.AgentRuntime.prepare_messages/2` appends the note the way
  `AshAgent.Loop` appends its guard notes.

  Pure: the input is the message list (ReqLLM-shaped, as `AshAgent.Loop.Guards`
  reads it), the output is a note line or nil. The note never fires twice in
  a row for one file: when the turn before the latest one already carried a
  qualifying edit on the same path, the previous call was already nudged.
  """

  @elixir ~w(.ex .exs)
  @markdown ~w(.md .mdx)

  # "Function-level or larger": a smaller change is a tweak the plain edit
  # is fine for, and a one-line edit never fires.
  @min_lines 4

  @doc """
  The note for the conversation's most recent tool turn, or nil: a
  function-level-or-larger plain `edit` on an Elixir file points at
  `edit_symbol`, on a Markdown file at `edit_section`. Never twice in a row
  for the same file.
  """
  @spec note([map()]) :: String.t() | nil
  def note(messages) when is_list(messages) do
    case tool_turns(messages) do
      [latest | older] ->
        latest
        |> big_edits()
        |> Enum.find_value(fn edit ->
          if nudged_before?(edit, older), do: nil, else: line(edit)
        end)

      _ ->
        nil
    end
  end

  def note(_), do: nil

  # The assistant turns that carry tool calls, newest first. One turn is one
  # assistant message's calls (its results follow as `role: :tool` messages).
  # Shape mirrors `AshAgent.Loop.Guards`: ReqLLM messages, calls in either
  # the atom- or string-keyed form, arguments a JSON string or a map.
  defp tool_turns(messages) do
    messages
    |> Enum.reverse()
    |> Enum.flat_map(fn
      %{role: :assistant} = m ->
        calls = m |> Map.get(:tool_calls) |> List.wrap()
        if calls == [], do: [], else: [Enum.map(calls, &call_parts/1)]

      _ ->
        []
    end)
  end

  defp call_parts(%{function: %{name: name, arguments: args}}), do: {name, decode(args)}

  defp call_parts(%{"function" => %{"name" => name, "arguments" => args}}),
    do: {name, decode(args)}

  defp call_parts(%{name: name, arguments: args}), do: {name, decode(args)}
  defp call_parts(_), do: {"unknown", %{}}

  defp decode(args) when is_binary(args) do
    case Jason.decode(args) do
      {:ok, map} when is_map(map) -> map
      _ -> %{}
    end
  end

  defp decode(args) when is_map(args), do: args
  defp decode(_), do: %{}

  # The turn's plain-edit calls big enough to steer on: `{path, lines, kind}`.
  # Only the plain `edit` counts — a call that already went through
  # `edit_symbol` needs no steering toward it.
  #
  # Tool arguments arrive wrapped (`%{"input" => %{...}}`, the Ash action
  # input the package serializes) or bare (the shape the unit tests and a
  # direct host integration pass); read the wrapped one first.
  defp big_edits(calls) do
    Enum.flat_map(calls, fn {name, args} ->
      input = args["input"] || args

      with "edit" <- base(name),
           path when is_binary(path) <- input["path"],
           kind when kind != nil <- kind(path),
           n <- lines(input["old_text"], input["new_text"]),
           true <- n >= @min_lines do
        [{path, n, kind}]
      else
        _ -> []
      end
    end)
  end

  # The tool's name after any `prefix__` (the package guards' convention).
  defp base(name), do: name |> to_string() |> String.split("__") |> List.last()

  defp kind(path) do
    ext = path |> Path.extname() |> String.downcase()

    cond do
      ext in @elixir -> :elixir
      ext in @markdown -> :markdown
      true -> nil
    end
  end

  # The size of the change: the larger of the text removed and the text
  # written, in lines. A trailing newline is not a line.
  defp lines(old, new), do: max(count(old), count(new))

  defp count(text) when is_binary(text) do
    text |> String.trim_trailing("\n") |> String.split("\n") |> length()
  end

  defp count(_), do: 0

  # "Never twice in a row for the same file": a qualifying edit on the same
  # path in the turn before the latest one means the previous model call
  # already carried this note.
  defp nudged_before?({path, _, _}, [previous | _]) do
    previous |> big_edits() |> Enum.any?(&(elem(&1, 0) == path))
  end

  defp nudged_before?(_, []), do: false

  defp line({path, n, :elixir}) do
    "edit on #{path} rewrote #{n} lines: for Elixir, edit_symbol replaces a whole " <>
      "function/attribute/@doc by name path (formats and compile-checks) — prefer it " <>
      "for function-level changes."
  end

  defp line({path, n, :markdown}) do
    "edit on #{path} rewrote #{n} lines: for Markdown, edit_section replaces a whole " <>
      "section by heading path — prefer it for section-level changes."
  end
end
