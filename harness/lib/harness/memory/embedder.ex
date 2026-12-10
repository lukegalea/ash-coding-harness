defmodule Harness.Memory.Embedder.Error do
  @moduledoc false
  defexception [:reason]
  def message(%{reason: reason}), do: "memory record write failed: #{inspect(reason)}"
end

defmodule Harness.Memory.Embedder do
  @moduledoc """
  The embeddings client for the memory records.

  `embed/1` POSTs texts to the configured endpoint (OpenAI-compatible
  `/v1/embeddings`, auth-none) in batches of 32 and returns one 1024-dim
  float list per input, in input order. A 5xx or transport failure retries
  once; anything else (4xx, malformed body) fails the call.

  Configuration (flat keys on the `:harness` app env; the
  config/runtime.exs entries read HARNESS_EMBED_URL / HARNESS_EMBED_MODEL):

    * `:embed_url`       — default `http://127.0.0.1:8081/v1/embeddings`
    * `:embed_model`     — default `Qwen/Qwen3-Embedding-0.6B-GGUF:Q8_0`
      (the REAL served id; the programme text omits the `-GGUF` segment)
    * `:embed_timeout`   — default 60 seconds (connect + receive)
    * `:embed_batch_size`— default 32
    * `:embed_adapter`   — default nil (the real Finch transport); a test
      sets a fake module implementing `run/1`

  The module works with no config entry at all (the defaults cover this
  box); every key is optional.

  ## Identity guard

  `model_identity/0` returns the configured model id. `write!/2` refuses a
  record whose `model_identity` differs from the currently configured one:
  embeddings from two models in one table are a poisoned cosine space. The
  sanctioned fix is a full re-embed: `reembed_all/1` re-embeds every record
  with the current model (owner-run; the `mix harness.memory.reembed_all`
  task is a one-line wrapper around it).
  """

  @default_url "http://127.0.0.1:8081/v1/embeddings"
  @default_model "Qwen/Qwen3-Embedding-0.6B-GGUF:Q8_0"
  @default_timeout 60_000
  @default_batch_size 32

  alias Harness.Memory.Record

  ## Embedding

  @doc """
  Embed `texts`, returning `{:ok, [float list]}` in input order.

  Batches are independent: a batch that fails after its one retry fails the
  whole call (partial embeddings would silently corrupt the index order).
  """
  def embed(texts) when is_list(texts) do
    texts
    |> Enum.chunk_every(batch_size())
    |> Enum.reduce_while({:ok, []}, fn chunk, {_status, acc} ->
      case embed_chunk(chunk) do
        {:ok, vectors} ->
          {:cont, {:ok, acc ++ vectors}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
  end

  @doc "The identity of the configured embedding model."
  def model_identity, do: model()

  ## Governed write

  @doc """
  Create a record through the embedder: the claim is embedded with the
  current model and the record written with the embedding and this model's
  identity. The identity guard runs first; any failure (a
  `{:identity_mismatch, ...}` guard refusal, an embed failure, or a rejected
  create) raises `Harness.Memory.Embedder.Error`.
  """
  def write!(attrs) when is_map(attrs) do
    case apply_write(attrs, nil) do
      {:ok, record} -> record
      {:error, reason} -> raise Harness.Memory.Embedder.Error, reason: reason
    end
  end

  @doc """
  The non-raising form of `write!/1` for best-effort callers (the
  extractor): an identity mismatch, an embed failure, or a rejected create
  comes back as `{:error, _}`.
  """
  def write(attrs, actor \\ nil) when is_map(attrs) do
    apply_write(attrs, actor)
  end

  defp apply_write(attrs, actor) do
    identity = model_identity()

    # A nil or absent model identity means "the current model"; a different
    # identity is refused by the guard.
    attrs = Map.put(attrs, :model_identity, Map.get(attrs, :model_identity) || identity)

    with :ok <- identity_guard(attrs, identity),
         {:ok, attrs} <- with_embedding(attrs),
         # The pinned Ash defaults `primary?` to false, so the map-form
         # create must name the action (the repo convention everywhere
         # else — ModelCall's :open, ToolCall's :journalize, the registry's
         # :register). Without it: "Required primary create action".
         {:ok, record} <-
           Ash.create(Record, attrs, action: :create, actor: owner(actor)) do
      {:ok, record}
    end
  end

  defp owner(nil), do: Harness.Execution.Identity.owner_actor()
  defp owner(actor), do: actor

  @doc """
  Re-embed every record with the current model, in place: the sanctioned
  recovery after the embedder model changes (the owner-run
  `mix harness.memory.reembed_all` path). Records are processed in id order;
  a record whose claim cannot be embedded or saved is reported, not skipped
  silently.
  """
  def reembed_all(actor \\ nil) do
    actor = actor || Harness.Execution.Identity.owner_actor()

    with {:ok, records} <-
           Ash.read(Record, sort: [id: :asc], actor: actor) do
      results =
        records
        |> Enum.reject(fn record -> is_nil(record.claim) end)
        |> Enum.map(fn record ->
          case embed([record.claim]) do
            {:ok, [vector]} ->
              case Ash.update(
                     record,
                     %{embedding: vector, model_identity: model_identity()},
                     action: :re_embed,
                     actor: actor
                   ) do
                {:ok, _} -> :ok
                {:error, reason} -> {:error, {record.id, reason}}
              end

            {:error, reason} ->
              {:error, {record.id, {:embed_failed, reason}}}
          end
        end)

      {:ok, results}
    end
  end

  ## Internals

  defp identity_guard(attrs, identity) do
    case Map.get(attrs, :model_identity) do
      nil -> :ok
      ^identity -> :ok
      other -> {:error, {:identity_mismatch, other, identity}}
    end
  end

  defp with_embedding(%{embedding: embedding} = attrs) when not is_nil(embedding) do
    {:ok, attrs}
  end

  defp with_embedding(%{claim: claim} = attrs) when is_binary(claim) do
    case embed([claim]) do
      {:ok, [vector]} ->
        {:ok, Map.put(attrs, :embedding, vector)}

      {:error, reason} ->
        {:error, {:embed_failed, reason}}
    end
  end

  defp with_embedding(_attrs) do
    {:error, :nothing_to_embed}
  end

  # "Retry once on 5xx / connection error": one retry, then fail.
  defp embed_chunk(chunk) do
    case attempt_embed(chunk) do
      {:ok, vectors} ->
        {:ok, vectors}

      {:error, {:retryable, reason}} ->
        case attempt_embed(chunk) do
          {:ok, vectors} -> {:ok, vectors}
          {:error, inner} -> {:error, {:exhausted_retries, inner, reason}}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp attempt_embed(chunk) do
    opts =
      [
        method: :post,
        url: url(),
        json: %{"model" => model(), "input" => chunk},
        receive_timeout: timeout()
      ] ++
        if adapter() do
          [adapter: adapter()]
        else
          []
        end

    request = Req.new(opts)

    case Req.Request.run_request(request) do
      {_, %Req.Response{status: status} = response} when status in 200..299 ->
        decode(response)

      {_, %Req.Response{status: status}} when status >= 500 ->
        {:error, {:retryable, {:http_status, status}}}

      {_, %Req.Response{status: status}} ->
        {:error, {:http_status, status}}

      {_, exception} when is_struct(exception, Exception) ->
        {:error, {:retryable, exception}}

      other ->
        {:error, {:malformed_response, other}}
    end
  end

  defp decode(response) do
    # The body arrives in three shapes: a JSON string (a fake adapter that
    # returns the encoded text), an already-decoded map (Req decodes
    # application/json responses), or a pre-decoded `{:ok, _}` / `{:error, _}`
    # tuple. Normalize to the tuple form, then match once.
    body =
      case response.body do
        {:ok, _} = decoded -> decoded
        {:error, _} = failed -> failed
        map when is_map(map) -> {:ok, map}
        binary when is_binary(binary) -> Jason.decode(binary)
        other -> {:error, {:unhandled_body, other}}
      end

    case body do
      {:ok, %{"data" => data}} when is_list(data) ->
        vectors =
          data
          |> Enum.sort_by(& &1["index"])
          |> Enum.map(& &1["embedding"])

        if length(vectors) == length(data) and Enum.all?(vectors, &is_list/1) do
          {:ok, vectors}
        else
          {:error, {:malformed_body, :incomplete_embeddings}}
        end

      {:ok, _} ->
        {:error, {:malformed_body, :missing_data}}

      {:error, reason} ->
        {:error, {:malformed_body, reason}}
    end
  end

  # Flat keys on the :harness app env (the config/runtime.exs entries use
  # HARNESS_EMBED_URL / HARNESS_EMBED_MODEL); built-in defaults mean the
  # module works with no config at all. The timeout/batch_size/adapter keys
  # are extras: they exist so tests can inject a fake adapter and so the
  # maintenance path can retune without recompiling.
  defp url, do: Application.get_env(:harness, :embed_url, @default_url)

  defp model, do: Application.get_env(:harness, :embed_model, @default_model)

  defp timeout, do: Application.get_env(:harness, :embed_timeout, @default_timeout)

  defp batch_size,
    do: Application.get_env(:harness, :embed_batch_size, @default_batch_size)

  defp adapter, do: Application.get_env(:harness, :embed_adapter, nil)
end
