defmodule Harness.Edit.Report do
  @moduledoc """
  The shared pieces of a structured edit (`Harness.Edit.Symbol`,
  `Harness.Edit.Markdown`, `Harness.Edit.Json`, `Harness.Edit.Rewrite`):
  the digest handshake before a write and the change report every edit
  returns.

  The report has the same shape the kit's text `edit` returns — the new
  digest, the changed line range, a numbered snippet and a unified diff —
  plus the edit's own fields (the symbol, section or operation count), so
  the model reads a structured edit exactly like a plain one and never
  needs to re-read the file to confirm.
  """

  alias AshAgentTools.Kit

  @context 3

  @doc """
  Checks a read `digest` against the text now on disk: `:ok` when they
  match (or no digest was given), `{:error, {:stale_file, _}}` otherwise.
  """
  @spec check_digest(String.t(), String.t() | nil) :: :ok | {:error, term()}
  def check_digest(_text, nil), do: :ok
  def check_digest(_text, ""), do: :ok

  def check_digest(text, expected) do
    if Kit.digest(text) == expected,
      do: :ok,
      else:
        {:error,
         {:stale_file, "the file changed since it was read (digest mismatch); read it again"}}
  end

  @doc """
  The change report: `path`, `digest`, `changed_lines`, `snippet` and
  `diff`, merged with `extra` (the edit's own fields).
  """
  @spec report(String.t(), String.t(), String.t(), map()) :: map()
  def report(rel, before, after_text, extra) do
    a = String.split(before, "\n")
    b = String.split(after_text, "\n")
    {first, last} = changed_range(a, b)

    snippet_from = max(first - @context, 1)
    snippet_to = min(last + @context, length(b))

    snippet =
      b
      |> Enum.slice((snippet_from - 1)..(snippet_to - 1)//1)
      |> Enum.with_index(snippet_from)
      |> Enum.map_join("\n", fn {line, n} -> "#{n}│#{line}" end)

    Map.merge(extra, %{
      path: rel,
      digest: Kit.digest(after_text),
      changed_lines: %{start_line: first, end_line: last},
      snippet: snippet,
      diff: Kit.Edit.unified_diff(rel, a, b)
    })
  end

  # The first and last line (1-based, in the new text) that differ.
  defp changed_range(a, b) do
    prefix = common_prefix(a, b, 0)

    suffix =
      common_prefix(Enum.reverse(Enum.drop(a, prefix)), Enum.reverse(Enum.drop(b, prefix)), 0)

    first = prefix + 1
    last = max(length(b) - suffix, first)
    {first, last}
  end

  defp common_prefix([x | a], [x | b], n), do: common_prefix(a, b, n + 1)
  defp common_prefix(_a, _b, n), do: n
end
