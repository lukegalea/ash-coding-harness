defmodule Harness.Mission.Judge.LexicalReranker do
  @moduledoc """
  Stage 2 of the acceptance judge (`AshAcceptance.Judge.Reranker`), deterministic:
  documents ordered by how many of the query's words they share (letters and
  digits, case folded), ties in their given order. The local serves serves no
  reranking model; stage 1 already fused BM25 with embedding cosine, so this
  stage only orders what recall kept.
  """

  @behaviour AshAcceptance.Judge.Component
  @behaviour AshAcceptance.Judge.Reranker

  @impl AshAcceptance.Judge.Component
  def configure(opts), do: {:ok, Map.new(opts)}

  @impl AshAcceptance.Judge.Component
  def identity(_conf),
    do: {:ok, %{"model" => "lexical-overlap-v1", "digest" => nil, "runtime" => "harness"}}

  @impl AshAcceptance.Judge.Reranker
  def rerank(_conf, query, documents, top_k) do
    words = words(query)

    {:ok,
     documents
     |> Enum.with_index()
     |> Enum.map(fn {doc, i} ->
       %{index: i, score: MapSet.size(MapSet.intersection(words, words(doc))) * 1.0}
     end)
     |> Enum.sort_by(&{-&1.score, &1.index})
     |> Enum.take(top_k)}
  end

  defp words(text),
    do:
      ~r/[[:alnum:]]+/u
      |> Regex.scan(String.downcase(text))
      |> List.flatten()
      |> MapSet.new()
end
