defmodule Harness.Edit.Route do
  @moduledoc """
  The intent-level edit router: one model-facing edit tool
  (`apply_edit`), whose *mechanism* is chosen here, deterministically, from
  the arguments the model already knows how to express — never by steering.

  The model names the file (`path`), the read digest (`digest`), and EXACTLY
  ONE selector:

    * `symbol` — an Elixir name path, as read's outline shows it
      (`Harness.Note.priority/0`, `Harness.Note@moduledoc`,
      `Harness.Note/actions/create`) → `Harness.Edit.Symbol` (the old
      `edit_symbol`);
    * `heading` — a Markdown heading path (`"Setup > Postgres"`) →
      `Harness.Edit.Markdown` (the old `edit_section`);
    * `pointer` — a JSON pointer (`"/a/0"`) → `Harness.Edit.Json` (the old
      `edit_json`), one operation: `value` sets it (JSON-decoded when it
      parses), `mode: "delete"` removes it;
    * `old_text` + `new_text` — an in-line exact-text replace →
      `AshAgentTools.Kit.Edit` (the old `edit`).

  `pick/1` validates the exactly-one-selector contract and returns the
  mechanism plus the underlying kit tool and its argument map, so the kit
  (`Harness.Tools.Kit.execute/3` with `apply_edit`) dispatches through the
  mechanism's own code path: each mechanism keeps its own digest and
  read-first semantics, and its own result shape. The kit tags the result
  with the chosen `mechanism`, which lands in the journaled tool result and
  makes the router's distribution queryable per run.

  Ambiguity and absence are *tool errors whose messages teach the contract*:
  the model reads them and retries correctly, without any prompt-side
  steering (the steering draws showed it does not move tool choice — the
  mechanism is the harness's job, not the model's).

  Two intents the model states unambiguously under the wrong field name are
  accepted rather than bounced (replay of the 12-10..12 journals: 7 of 558 calls): `old_text` with the replacement sent as
  `new_source` or `content` (and no `new_text`), and `symbol` with the
  replacement sent as `new_text` (and no `new_source`). The replacement is
  the model's own text, never guessed; the result records the reading in
  `normalized`. Everything else the contract refuses stays refused, and the
  error names the exact field that is missing and echoes the call's shape
  (field names and sizes, never contents).
  """

  # Each companion field belongs to one selector: the replacement text of a
  # symbol edit, the body of a heading edit, the value of a pointer edit and
  # the replacement of a text edit.
  @companions [
    {"new_source", "symbol"},
    {"content", "heading"},
    {"value", "pointer"},
    {"new_text", "old_text"}
  ]

  @selectors ["symbol", "heading", "pointer", "old_text"]

  @doc """
  Routes one `apply_edit` argument map (string keys, as dispatched). Returns
  `{:ok, mechanism, tool, tool_args, normalized}` — the mechanism atom, the
  underlying kit tool name, the exact argument map that tool takes, and the
  list of field renames applied to the call (usually `[]`) — or
  `{:error, message}` when the contract is violated.
  """
  @spec pick(map()) ::
          {:ok, :text | :symbol | :section | :json, String.t(), map(), [String.t()]}
          | {:error, String.t()}
  def pick(args) when is_map(args) do
    {args, normalized} = normalize(args)
    given = for s <- @selectors, present?(Map.get(args, s)), do: s

    case given do
      [] ->
        {:error, unmet_message(args)}

      [one] ->
        with {:ok, mechanism, tool, tool_args} <- route(args, one),
             do: {:ok, mechanism, tool, tool_args, normalized}

      many ->
        {:error,
         "apply_edit takes exactly one selector; got #{Enum.join(many, ", ")}. " <>
           "They are mutually exclusive: pick the one that matches the file you are editing " <>
           "(symbol for Elixir, heading for Markdown, pointer for JSON, old_text+new_text for any file). " <>
           "Received: #{shape(args)}."}
    end
  end

  # A replacement the model sent under another name, with its selector
  # unambiguous: `old_text` + exactly one of `new_source` / `content` and no
  # `new_text`; `symbol` (alone) + `new_text` and no `new_source`.
  defp normalize(args) do
    cond do
      only_selector?(args, "old_text") and not present_or_empty?(Map.get(args, "new_text")) ->
        case for(f <- ["new_source", "content"], present?(Map.get(args, f)), do: f) do
          [field] ->
            {Map.put(args, "new_text", Map.fetch!(args, field)), ["#{field} read as new_text"]}

          _none_or_both ->
            {args, []}
        end

      only_selector?(args, "symbol") and not present?(Map.get(args, "new_source")) and
        present?(Map.get(args, "new_text")) and Map.get(args, "mode") != "delete" ->
        {Map.put(args, "new_source", Map.fetch!(args, "new_text")),
         ["new_text read as new_source"]}

      true ->
        {args, []}
    end
  end

  defp only_selector?(args, selector),
    do: for(s <- @selectors, present?(Map.get(args, s)), do: s) == [selector]

  # An empty string is a value for new_text (it deletes); only nil is absent.
  defp present_or_empty?(nil), do: false
  defp present_or_empty?(_), do: true

  defp present?(nil), do: false
  defp present?(""), do: false
  defp present?(_), do: true

  defp route(args, "symbol"),
    do:
      {:ok, :symbol, "edit_symbol",
       slice(args, ["path", "digest", "symbol", "new_source", "mode"])}

  defp route(args, "heading"),
    do:
      {:ok, :section, "edit_section",
       slice(args, ["path", "digest", "heading", "content", "mode"])}

  defp route(args, "old_text") do
    case Map.get(args, "new_text") do
      nil ->
        {:error,
         "apply_edit got old_text without new_text (it was null or missing). Resend the call " <>
           "with both: new_text is the replacement for old_text, or the empty string \"\" to delete " <>
           "old_text. Received: #{shape(args)}, new_text missing. Nothing was changed."}

      new_text ->
        tool_args =
          slice(args, ["path", "digest", "old_text", "replace_all"])
          |> Map.put("new_text", new_text)

        {:ok, :text, "edit", tool_args}
    end
  end

  defp route(args, "pointer") do
    mode = Map.get(args, "mode") || "set"

    case mode do
      m when m in ["set", "delete"] ->
        with {:ok, value} <- json_value(args["value"], m) do
          op =
            %{"op" => m, "pointer" => args["pointer"]}
            |> then(fn op -> if value == :absent, do: op, else: Map.put(op, "value", value) end)

          tool_args = args |> slice(["path", "digest", "schema"]) |> Map.put("operations", [op])
          {:ok, :json, "edit_json", tool_args}
        end

      other ->
        {:error,
         "apply_edit's pointer selector takes mode \"set\" (the default, with value) or \"delete\"; " <>
           "got #{inspect(other)}."}
    end
  end

  # The `value` argument is a string on the wire (there is no open JSON type
  # in the governed tool schema); decode it so a JSON pointer can set
  # numbers, booleans, arrays and objects, not only strings. A string that
  # does not parse as JSON is the value itself.
  defp json_value(nil, "set"),
    do: {:error, "apply_edit's pointer selector needs value (to set), or mode: \"delete\"."}

  defp json_value(nil, "delete"), do: {:ok, :absent}

  defp json_value(raw, _mode) do
    case Jason.decode(raw) do
      {:ok, decoded} -> {:ok, decoded}
      {:error, _} -> {:ok, raw}
    end
  end

  defp slice(args, keys), do: Map.take(args, keys)

  # No selector was given. When a companion field arrived without its
  # selector, name the exact missing field; either way echo the call's shape.
  defp unmet_message(args) do
    base =
      "apply_edit needs exactly one selector: symbol (an Elixir name path), heading " <>
        "(a Markdown heading path), pointer (a JSON pointer), or old_text with new_text " <>
        "(an in-line replace). None was given"

    case for({field, sel} <- @companions, present?(Map.get(args, field)), do: {field, sel}) do
      [] ->
        base <>
          "; read the file first and pass the digest from your read. Received: #{shape(args)}."

      orphans ->
        missing =
          Enum.map_join(orphans, " ", fn {field, sel} ->
            "#{field} is the #{role(field)} of a `#{sel}` edit but #{sel} is missing (#{sel_hint(sel)})."
          end)

        base <> ". " <> missing <> " Received: #{shape(args)}."
    end
  end

  defp role("new_source"), do: "replacement source"
  defp role("content"), do: "section body"
  defp role("value"), do: "value"
  defp role("new_text"), do: "replacement"

  defp sel_hint("symbol"),
    do:
      "add symbol, the name path from read's outline; or to replace an exact snippet send old_text with new_text instead"

  defp sel_hint("heading"), do: "add heading, the Markdown heading path"
  defp sel_hint("pointer"), do: "add pointer, the JSON pointer"
  defp sel_hint("old_text"), do: "add old_text, the exact snippet to replace"

  # The call's shape, never its contents: each non-empty field with its size.
  defp shape(args) do
    args
    |> Enum.reject(fn {_k, v} -> is_nil(v) or v == "" end)
    |> Enum.sort()
    |> Enum.map_join(", ", fn
      {k, v} when k in ["path", "symbol", "heading", "pointer", "mode"] and is_binary(v) ->
        "#{k}=#{String.slice(v, 0, 80)}"

      {k, "sha256:" <> _ = v} when k == "digest" ->
        "#{k}=#{String.slice(v, 0, 17)}…"

      {k, v} when is_binary(v) ->
        "#{k}=(#{length(String.split(v, "\n"))} line(s), #{byte_size(v)} bytes)"

      {k, v} ->
        "#{k}=#{inspect(v)}"
    end)
  end

  @doc """
  The refusal text for a stale digest: the guard has already refused the
  call and nothing was written. `current` is the file as it stands now, so
  the message can carry what a re-read would have told the model: the fresh
  digest, the size, and — for the text selector — whether `old_text` still
  occurs exactly once (the edit's target is byte-identical to what the model
  asserts, so resending with the fresh digest is safe without a read).
  Symbol, heading and pointer selectors get the digest and size only.
  """
  @spec stale_message(map(), String.t()) :: String.t()
  def stale_message(args, current) when is_map(args) and is_binary(current) do
    digest = AshAgentTools.Kit.digest(current)
    lines = length(String.split(current, "\n"))

    replace_all = Map.get(args, "replace_all")

    locator =
      case Map.get(args, "old_text") do
        old when is_binary(old) and old != "" and replace_all != true ->
          case :binary.matches(current, old) do
            [{pos, _}] ->
              line = 1 + length(:binary.matches(binary_part(current, 0, pos), "\n"))

              " Your old_text still occurs exactly once (line #{line}), so that target is unchanged: " <>
                "resend the same edit with digest #{digest}; no read is needed."

            [] ->
              " Your old_text no longer matches exactly: read the file before editing."

            many ->
              " Your old_text now occurs #{length(many)} times: read the file before editing."
          end

        _other ->
          " If the change was your own earlier edit, pass this digest on the next call; " <>
            "otherwise read the file."
      end

    "the file changed since it was read (digest mismatch: an earlier edit of it, even one sent in " <>
      "this same turn, moves the digest); nothing was written. It is now " <>
      "#{digest} (#{lines} lines)." <> locator
  end

  @doc """
  The refusal text for a symbol that does not resolve. `suggestions` are the
  nearest editable name paths (as `Harness.Edit.Symbol` returns them). A name
  that is the prefix of some of them (`Harness.Note/actions` over
  `Harness.Note/actions/record`) is a DSL *section*: sections are not
  editable symbols, their entities are — 8 of the 11 `symbol_not_found`
  refusals of the 12-10..12 journals asked for a section.
  """
  @spec not_found_message(String.t(), [String.t()]) :: String.t()
  def not_found_message(symbol, suggestions) do
    case Enum.filter(suggestions, &String.starts_with?(&1, symbol <> "/")) do
      [] ->
        "#{symbol} is not a symbol in this file. Closest: #{Enum.join(suggestions, ", ")}. " <>
          "Use the name path exactly as read's outline shows it, or replace an exact snippet " <>
          "with old_text + new_text."

      entities ->
        "#{symbol} is a section, not an editable symbol: edit one of its entities " <>
          "(#{Enum.join(entities, ", ")}), or replace the whole section with old_text + new_text."
    end
  end
end
