defmodule Harness.Induction.Laws.Pattern do
  @moduledoc """
  Tokens and patterns for the law-detector IR.

  A token is a qualified call name as it appears in source (`Repo.query!`,
  `Ash.read!`, `Demo.Query.a1`). A candidate's `all` tokens compile into one
  lookahead-conjoined regex, its `none` tokens likewise; the IR's detectors
  carry those regexes and the vendored judge does the matching.
  """

  @token ~r/\b[A-Z][A-Za-z0-9_]*(?:\.[A-Z][A-Za-z0-9_]*)*\.[a-z_][A-Za-z0-9_]*[?!]?/
  @never_matching ~r/\b\B/

  @doc "The qualified call names in `binary`, first-seen order, no duplicates."
  @spec tokens(String.t()) :: [String.t()]
  def tokens(binary) when is_binary(binary) do
    Regex.scan(@token, binary)
    |> Enum.map(&hd/1)
    |> Enum.uniq()
  end

  @doc """
  The vocabulary a learner may draw on: tokens from every line of every
  case, ranked by confirmed-line count descending (a token the evidence
  points at first), then by total-line count ascending (a rare token before
  a ubiquitous one), then lexically. Capped at `opts[:max_tokens]`.
  """
  @spec vocabulary([map()], keyword()) :: [String.t()]
  def vocabulary(cases, opts \\ []) do
    cap = Keyword.get(opts, :max_tokens, 48)

    cases
    |> Enum.flat_map(fn case ->
      confirmed = MapSet.new(case.violations)

      case.source
      |> String.split(["\r\n", "\n"])
      |> Enum.with_index(1)
      |> Enum.flat_map(fn {line, no} ->
        for token <- tokens(line), do: {token, no in confirmed}
      end)
    end)
    |> Enum.frequencies_by(fn {token, confirmed?} -> {token, confirmed?} end)
    |> then(fn freqs ->
      for token <- freqs |> Enum.map(fn {{t, _}, _} -> t end) |> Enum.uniq() do
        confirmed = Map.get(freqs, {token, true}, 0)
        total = Map.get(freqs, {token, true}, 0) + Map.get(freqs, {token, false}, 0)
        {token, confirmed, total}
      end
    end)
    |> Enum.sort_by(fn {token, confirmed, total} -> {-confirmed, total, token} end)
    |> Enum.take(cap)
    |> Enum.map(&elem(&1, 0))
  end

  @doc """
  One lookahead per token, conjoined: `(?=.*token)` for each — the per-line
  form prefixed with `^`, the whole-source form (a `:file` detector matches
  the entire source, where `.*` stops at the first newline) using a
  `[\s\S]` gap. `nil` for no tokens.
  """
  @spec regex([String.t()], boolean()) :: Regex.t() | nil
  def regex(tokens, whole? \\ false)

  def regex([], _whole?), do: nil

  def regex(tokens, whole?) when is_list(tokens) do
    gap = if whole?, do: "[\\s\\S]*", else: ".*"

    source =
      tokens
      |> Enum.map(&("(?=" <> gap <> Regex.escape(&1) <> ")"))
      |> Enum.join()

    Regex.compile!(if(whole?, do: source, else: "^" <> source))
  end

  @doc "A pattern that matches nothing, for the kinds that require one."
  @spec never_matching() :: Regex.t()
  def never_matching, do: @never_matching
end
