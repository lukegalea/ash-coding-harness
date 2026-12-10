defmodule Harness.Memory.Search do
  @moduledoc """
  Hybrid search over the memory records: a keyword leg and a vector leg,
  fused, capped at top-k, annotated for staleness, with an optional
  rerank stage.

  ## The legs

  * **Keyword** — the query is tokenized (whitespace/punctuation-delimited
    tokens of 3+ chars, lowercased; `%`/`_` removed so a token pattern is
    exactly a case-insensitive substring), then an `ILIKE ANY` match over
    `claim OR source_path` within the `scope`, excluding rejected and
    superseded records. A keyword hit's score is
    `matched_tokens / total_tokens` — a quality rank in `(0, 1]`, so the
    hit that matches the most of the query's tokens ranks first, with the
    record id as the deterministic tie-break. Records with a `nil`
    embedding are reachable only through this leg.
  * **Vector** — the query is embedded (`Harness.Memory.Embedder`), then
    the top 40 records of the `scope` (non-nil embedding, not rejected,
    not superseded) are ordered SQL-side by pgvector cosine distance
    (`embedding <=> $1`). The reported score is the in-process cosine
    similarity `1 - cosine(query_vec, record_vec)` over the decoded
    vectors, in `[0, 1]` for unit vectors. The SQL order selects the
    candidate set; the in-process sort (score desc, id asc) makes the
    final order fully deterministic.

  The legs are merged per record (a record in both legs keeps the higher
  score), capped at `k`, and every returned hit is annotated
  `stale: Harness.Memory.Staleness.stale?(hit)` (the default
  `&File.read!/1` reader).

  A leg that fails (embed down, a query error) degrades to `[]` with a
  warning; search never raises for a degraded leg.

  ## The rerank stage

  `config :harness, :memory, rerank: [enabled:, url:, model:, adapter:]`
  (the runtime.exs block ships with `enabled: false` — no reranker is
  deployed yet). When enabled, the fused candidates — in fused-score
  order, up to 40 — are POSTed as documents to `<url>/rerank`
  (OpenAI/Jina-style body `{"model", "query", "documents"}`, response
  `{"results": [{"index", "relevance_score"}]}`); each candidate's score
  is replaced by its `relevance_score` (the model's own scale) and the
  order recomputed (record id on ties). Any failure degrades to the
  fused scores. `adapter:` (like the embedder's) accepts a fake `run/1`
  module for tests.

  ## Hit shape

  `search/3` returns `{:ok, hits}` where each hit is a flat map merging
  all of the record's attributes (`id`, `scope`, `record_type`, `claim`,
  `source_path`, `source_run_id`, `source_step_id`,
  `verification_status`, `model_identity`, `embedding`, `cited_digest`,
  `superseded_by`, `verified_at`) with `score: float` and `stale:
  boolean`, sorted by score descending (record id ascending on ties).

  ## The `memory_search` tool

  `run/1` is the `memory_search` tool action implementation
  (`Harness.ToolCall`): it takes the tool argument map (`query`, `k`,
  `scope`), runs `search/3`, and formats the hits for the model.
  """

  require Logger

  # `Ash.Query.filter/2` is a macro; the qualified call below
  # (`Ash.Query.filter(Record, ...)`), which requires the module. `import`
  # alone leaves qualified macro calls unexpanded (the 11-17 compile
  # failure: undefined attribute variables in both filter blocks).
  require Ash.Query
  import Ash.Expr
  alias Harness.Memory.{Embedder, Record, Staleness}

  @default_k 5
  @max_k 50
  @vector_candidate_cap 40
  @keyword_candidate_cap 200
  @rerank_input_cap 40
  @rerank_timeout 60_000

  # -- search/3 ---------------------------------------------------------------

  @doc """
  Search the memory records of `scope` for `query`; returns the top `k`
  hits (see the moduledoc for the legs, the fusion rule and the hit
  shape).
  """
  def search(query, k \\ @default_k, scope \\ "project")
      when is_binary(query) and is_integer(k) and k > 0 and is_binary(scope) do
    if String.trim(query) == "" do
      {:ok, []}
    else
      k = min(k, @max_k)

      keywords = keyword_hits(query, scope)
      vectors = vector_hits(query, scope)

      hits =
        [keywords, vectors]
        |> merge_hits()
        |> Enum.sort_by(fn hit -> {-hit.score, id_key(hit.id)} end)
        |> rerank(query)
        |> Enum.sort_by(fn hit -> {-hit.score, id_key(hit.id)} end)
        |> Enum.take(k)
        |> Enum.map(fn hit -> Map.put(hit, :stale, Staleness.stale?(hit)) end)

      {:ok, hits}
    end
  end

  # -- the memory_search tool -------------------------------------------------

  @doc false
  def run(args) when is_map(args) do
    query = Map.get(args, "query")
    scope = if is_binary(Map.get(args, "scope")), do: Map.get(args, "scope"), else: "project"
    k = Map.get(args, "k")

    cond do
      not is_binary(query) or String.trim(query) == "" ->
        {:error, "query is required"}

      true ->
        case parse_k(k) do
          {:error, reason} ->
            {:error, reason}

          k ->
            {:ok, hits} = search(query, k, scope)
            {:ok, %{count: length(hits), hits: Enum.map(hits, &format_hit/1)}}
        end
    end
  end

  defp format_hit(hit) do
    %{
      id: hit.id,
      claim: hit.claim,
      record_type: hit.record_type,
      source_path: hit.source_path,
      provenance: %{
        run_id: uuid_str(hit.source_run_id),
        step_id: uuid_str(hit.source_step_id)
      },
      verification_status: hit.verification_status,
      score: hit.score,
      stale: hit.stale
    }
  end

  defp parse_k(nil), do: @default_k
  defp parse_k(k) when is_integer(k) and k > 0, do: min(k, @max_k)
  defp parse_k(k), do: {:error, "k must be a positive integer, got: #{inspect(k)}"}

  defp uuid_str(nil), do: nil
  defp uuid_str(id) when is_binary(id), do: id
  defp uuid_str(other), do: inspect(other)

  # -- the keyword leg ---------------------------------------------------------

  defp keyword_hits(query, scope) do
    tokens = tokenize(query)

    if tokens == [] do
      []
    else
      patterns = Enum.map(tokens, fn token -> "%" <> token <> "%" end)

      records =
        Record
        |> Ash.Query.new()
        |> Ash.Query.filter(
          scope == ^scope and
            verification_status != :rejected and
            is_nil(superseded_by) and
            fragment(
              "claim ILIKE ANY(?::text[]) OR source_path ILIKE ANY(?::text[])",
              ^patterns,
              ^patterns
            )
        )
        |> Ash.Query.sort([{:id, :asc}])
        |> Ash.Query.limit(@keyword_candidate_cap)
        # Internal read path: the caller (search/3, the memory_search tool)
        # is not the owner actor, so authorization is bypassed here — the
        # scope + status filters above are the access control.
        |> Ash.read(authorize?: false)

      case records do
        {:ok, records} ->
          total = length(tokens)

          Enum.map(records, fn record ->
            matches = match_count(tokens, record.claim || "", record.source_path || "")
            hit(record, matches / total)
          end)

        {:error, reason} ->
          Logger.warning("memory search: keyword leg failed: #{inspect(reason)}")
          []
      end
    end
  end

  # Whitespace/punctuation-delimited tokens of 3+ chars (ILIKE is
  # case-insensitive, so lowercased), with LIKE wildcards removed so each
  # pattern is exactly a case-insensitive substring match. Capped so a
  # pathological query cannot build an unbounded pattern list.
  defp tokenize(query) do
    query
    |> String.downcase()
    |> String.split(~r/[[:space:][:punct:]]+/, trim: true)
    |> Enum.map(&String.replace(&1, ~r/[%_]/, ""))
    |> Enum.reject(&(String.length(&1) < 3))
    |> Enum.uniq()
    |> Enum.take(20)
  end

  defp match_count(tokens, claim, path) do
    claim_l = String.downcase(claim)
    path_l = String.downcase(path)

    Enum.count(tokens, fn token ->
      String.contains?(claim_l, token) or String.contains?(path_l, token)
    end)
  end

  # -- the vector leg ------------------------------------------------------------

  defp vector_hits(query, scope) do
    case embed_query(query) do
      {:ok, qv} ->
        # Pass the query vector as an %Ash.Vector{} struct: the pgvector
        # extension encodes it in binary format with the correct dimension
        # (1024). A text literal would instead be re-encoded through the
        # type's list clause, which treats every byte of the text as a
        # float-32 (pgvector: "different vector dimensions 1024 and 4097").
        qvec =
          case Ash.Vector.new(qv) do
            {:ok, vec} -> vec
            {:error, _} -> nil
          end

        records =
          Record
          |> Ash.Query.new()
          |> Ash.Query.filter(
            scope == ^scope and
              verification_status != :rejected and
              is_nil(superseded_by) and
              not is_nil(embedding)
          )
          |> Ash.Query.sort([
            {calc(fragment("embedding <=> ?::vector", ^qvec), type: :float), :asc}
          ])
          |> Ash.Query.limit(@vector_candidate_cap)
          # Internal read path: authorization bypassed as in the keyword leg.
          |> Ash.read(authorize?: false)

        case records do
          {:ok, records} ->
            Enum.map(records, fn record ->
              # Cosine similarity, not distance: higher is better, the same
              # direction as the keyword match-ratio, so the fused
              # `max/2` below mixes comparable quantities.
              score = cosine(qv, Ash.Vector.to_list(record.embedding))
              hit(record, score)
            end)

          {:error, reason} ->
            Logger.warning("memory search: vector leg failed: #{inspect(reason)}")
            []
        end

      {:error, reason} ->
        Logger.warning("memory search: vector leg disabled (embed failed): #{inspect(reason)}")
        []
    end
  end

  # The embedder is a governed write dependency; a raise anywhere in the
  # transport (or a malformed result) degrades the leg to [].
  defp embed_query(query) do
    try do
      case Embedder.embed([query]) do
        {:ok, [qv | _]} when is_list(qv) ->
          {:ok, qv}

        {:ok, other} ->
          {:error, {:unexpected_embed_result, other}}

        {:error, reason} ->
          {:error, reason}
      end
    rescue
      e ->
        {:error, {:embed_raised, Exception.message(e)}}
    end
  end

  # -- fusion ---------------------------------------------------------------------

  defp merge_hits(legs) do
    legs
    |> Enum.concat()
    |> Enum.reduce(%{}, fn hit, acc ->
      case Map.get(acc, hit.id) do
        nil ->
          Map.put(acc, hit.id, hit)

        existing ->
          Map.put(acc, hit.id, Map.put(existing, :score, max(existing.score, hit.score)))
      end
    end)
    |> Map.values()
  end

  # -- the rerank stage ------------------------------------------------------------

  # Pipe-ordered: called as `hits |> rerank(query)`.
  defp rerank(hits, query) do
    cfg = Application.get_env(:harness, :memory, []) |> Keyword.get(:rerank, [])

    if Keyword.get(cfg, :enabled, false) and hits != [] do
      docs = hits |> Enum.take(@rerank_input_cap) |> Enum.map(& &1.claim)

      case rerank_request(cfg, query, docs) do
        {:ok, scores} ->
          hits
          |> Enum.with_index()
          |> Enum.map(fn {hit, idx} -> Map.put(hit, :score, Map.get(scores, idx, hit.score)) end)

        {:error, reason} ->
          Logger.warning(
            "memory search: rerank stage failed, keeping fused scores: #{inspect(reason)}"
          )

          hits
      end
    else
      hits
    end
  end

  defp rerank_request(cfg, query, docs) do
    url = Keyword.get(cfg, :url)
    model = Keyword.get(cfg, :model)

    if is_binary(url) and is_binary(model) do
      opts =
        [
          method: :post,
          url: url <> "/rerank",
          json: %{"model" => model, "query" => query, "documents" => docs},
          # Req validates top-level options; only :receive_timeout is a Req
          # option (:connect_timeout is Finch-adapter-level and would raise
          # "unknown option" here).
          receive_timeout: @rerank_timeout
        ] ++
          if adapter = Keyword.get(cfg, :adapter) do
            [adapter: adapter]
          else
            []
          end

      request = Req.new(opts)

      case Req.Request.run_request(request) do
        {_, %Req.Response{status: status, body: body}} when status in 200..299 ->
          case decode_body(body) do
            {:ok, %{"results" => results}} when is_list(results) ->
              scores =
                Enum.reduce(results, %{}, fn item, acc ->
                  case item do
                    %{"index" => index, "relevance_score" => score} ->
                      Map.put(acc, index, score)

                    _ ->
                      acc
                  end
                end)

              if map_size(scores) > 0 do
                {:ok, scores}
              else
                {:error, {:malformed_body, :no_scored_results}}
              end

            {:ok, other} ->
              {:error, {:malformed_body, other}}

            {:error, reason} ->
              {:error, {:malformed_body, reason}}
          end

        {_, %Req.Response{status: status}} ->
          {:error, {:http_status, status}}

        {_, exception} when is_struct(exception, Exception) ->
          {:error, exception}

        other ->
          {:error, {:malformed_response, other}}
      end
    else
      {:error, :rerank_not_configured}
    end
  end

  # Req's default transport collects the body as a binary; a fake adapter
  # (tests) may return an already-decoded map.
  defp decode_body(body) do
    case body do
      map when is_map(map) ->
        {:ok, map}

      binary when is_binary(binary) ->
        Jason.decode(binary)

      other ->
        {:error, {:decode_failed, other}}
    end
  end

  # -- shared ------------------------------------------------------------------------

  defp hit(record, score) do
    record
    |> Map.from_struct()
    # Ash enums read back as atoms; the tool layer hands these maps to the
    # model as text, so present the string form.
    |> Map.put(:verification_status, to_string(record.verification_status))
    |> Map.merge(%{score: score, stale: false})
  end

  defp id_key(nil), do: ""
  defp id_key(id) when is_binary(id), do: id
  defp id_key(other), do: inspect(other)

  defp cosine(a, b) when is_list(a) and is_list(b) and length(a) == length(b) do
    dot = Enum.zip(a, b) |> Enum.reduce(0.0, fn {x, y}, acc -> acc + x * y end)
    na = norm(a)
    nb = norm(b)

    if na > 0.0 and nb > 0.0 do
      dot / (na * nb)
    else
      0.0
    end
  end

  defp cosine(_a, _b), do: 0.0

  defp norm(v) do
    v |> Enum.reduce(0.0, fn x, acc -> acc + x * x end) |> :math.sqrt()
  end
end
