defmodule Harness.Exemplar.Judge do
  @moduledoc """
  The judge of the exemplar's judged criterion: the acceptance judge
  (`AshAcceptance.Judge`, loaded by `Harness.Mission.Judge`) wired for a business task
  with a **cloud chat model that is not the doer's**, and no local fleet.

    * stage 1 recall: `Harness.Exemplar.Judge.HashEmbedder`, a deterministic hashed
      bag-of-words embedding (the evidence is a handful of recorded checks, so recall is
      not where the judgement is);
    * stage 2 rerank: `Harness.Mission.Judge.LexicalReranker`;
    * stages 3 and 4: `Harness.Exemplar.Judge.Chat`, the `AshAcceptance.Judge.Decider` and
      `Verdicter` behaviours over OpenRouter chat completions with a JSON schema
      (`model/0`, default `deepseek/deepseek-v4.1-flash-1017`, the registry's
      `deepseek-v41-flash`): a different call and a different model from the doer
      (`qwen38-27b`). Why not `AshJudgments.Acceptance`: it runs on a typed-decision
      endpoint (`ReqLLM` *evaluate*: `/v1/systemone`, `/decisions`), which no hosted chat
      model offers, and the local one is on the machine the long local runs use;
    * the ledger: `Harness.Mission.Judge.SpanLedger`.

  The cloud use is the owner's registry decision (`Harness.Model.Select`): `configure!/0`
  refuses unless `HARNESS_CLOUD_APPROVED` names `openrouter`. The key stays in
  `OPENROUTER_API_KEY`, read from the environment by `Harness.Exemplar.Judge.Chat` and never
  recorded.

  **No band table is certified**, so the judge never admits: a judged criterion the model
  answers is `review` (a person decides), carrying the model's own `supports` or
  `contradicts` in the verdict entry. That is the documented rule, not a bug of this wiring.
  """

  @model "deepseek/deepseek-v4.1-flash-1017"

  @doc "The judge model's OpenRouter id (`HARNESS_EXEMPLAR_JUDGE_MODEL` overrides)."
  @spec model() :: String.t()
  def model, do: System.get_env("HARNESS_EXEMPLAR_JUDGE_MODEL") || @model

  @doc """
  Configures the application for the judge and returns its configuration. Raises when
  the cloud provider is not acknowledged.
  """
  @spec configure!() :: keyword()
  def configure! do
    approved = (System.get_env("HARNESS_CLOUD_APPROVED") || "") |> String.split(",", trim: true)

    unless "openrouter" in Enum.map(approved, &String.trim/1) do
      raise "the exemplar judge is a cloud model: set HARNESS_CLOUD_APPROVED=openrouter"
    end

    judge = config()
    Application.put_env(:harness, Harness.Mission.Judge, judge: judge)
    Harness.Mission.Judge.reset()
    judge
  end

  @doc "The `AshAcceptance.Judge` configuration."
  @spec config() :: keyword()
  def config do
    chat = [model: model(), api_key_env: "OPENROUTER_API_KEY", concurrency: 4]

    [
      embedder: {Harness.Exemplar.Judge.HashEmbedder, []},
      reranker: {Harness.Mission.Judge.LexicalReranker, []},
      decider: {Harness.Exemplar.Judge.Chat, chat},
      verdicter: {Harness.Exemplar.Judge.Chat, chat},
      ledger: {Harness.Mission.Judge.SpanLedger, []},
      timeout_ms: 180_000
    ]
  end
end

defmodule Harness.Exemplar.Judge.Chat do
  @moduledoc """
  Stages 3 and 4 of the acceptance judge (`AshAcceptance.Judge.Decider` and `Verdicter`) over
  an OpenAI-compatible chat endpoint (OpenRouter by default), for models that return a JSON
  answer under a schema but no log-probabilities.

    * `decide/3`: one call per candidate atom, answering `answer` (`supports`, `contradicts`
      or `irrelevant`) and `confidence`. The package's own adapter (`AshAcceptance.Adapters.Vllm`)
      reads option probabilities off the token log-probabilities; a hosted reasoning model
      returns none, so the probabilities here are **verbalised**: the stated confidence on the
      answer and the rest split evenly. They are a model's words, not a calibrated measure, and
      the band table is what decides whether anything they say is admitted.
    * `verdict/2`: `AshAcceptance.Adapters.OpenAICompatible.verdict/3`, the package's schema-
      constrained verdict, with reasoning off. It carries no verdict confidence (the
      chat-completions instrument measures none), so under a certified band table
      (`AshAcceptance.Bands`) its verdicts stay `review` and a person decides: the package
      admits no verdict without a confidence it can compare with the table's minimum.

  Options: `model`, `api_key_env`, `base_url` (default OpenRouter's), `timeout_ms`,
  `concurrency`, `http` (a stub for tests).
  """

  @behaviour AshAcceptance.Judge.Component
  @behaviour AshAcceptance.Judge.Decider
  @behaviour AshAcceptance.Judge.Verdicter

  alias AshAcceptance.Adapters.{Http, OpenAICompatible}

  @system "Apply the supplied criterion to the supplied evidence. Choose exactly one option. " <>
            "Judge only the evidence given."

  @impl AshAcceptance.Judge.Component
  def configure(opts) do
    with {:ok, key} <- Http.env(opts[:api_key_env], "judge API key") do
      {:ok,
       %{
         base_url: String.trim_trailing(opts[:base_url] || "https://openrouter.ai/api/v1", "/"),
         model: opts[:model],
         api_key: key,
         timeout_ms: opts[:timeout_ms] || 120_000,
         concurrency: opts[:concurrency] || 4,
         http: opts[:http]
       }}
    end
  end

  @impl AshAcceptance.Judge.Component
  def identity(conf),
    do: {:ok, %{"model" => conf.model, "digest" => nil, "runtime" => "chat-completions"}}

  @impl AshAcceptance.Judge.Decider
  def decide(conf, request, candidates) do
    candidates
    |> Task.async_stream(&decide_one(conf, request, &1),
      max_concurrency: conf.concurrency,
      timeout: :infinity,
      ordered: true
    )
    |> Enum.reduce_while({:ok, []}, fn
      {:ok, {:ok, d}}, {:ok, acc} -> {:cont, {:ok, [d | acc]}}
      {:ok, {:error, _} = error}, _acc -> {:halt, error}
    end)
    |> case do
      {:ok, ds} -> {:ok, Enum.reverse(ds)}
      error -> error
    end
  end

  @doc "The chat body of one decision (the criterion first, the atom last)."
  @spec decision_body(String.t(), map(), %{id: String.t(), text: String.t()}) :: map()
  def decision_body(model, request, %{id: id, text: text}) do
    ids = Enum.map(request["options"], & &1["id"])
    options = Enum.map_join(request["options"], "\n", &"- #{&1["id"]}: #{&1["description"]}")

    %{
      "model" => model,
      "messages" => [
        %{"role" => "system", "content" => @system},
        %{
          "role" => "user",
          "content" =>
            "#{request["question"]}\n\nOptions:\n#{options}\n\n#{request["notes"]}\n\nEvidence:\n" <>
              Jason.encode!(%{"id" => id, "text" => text})
        }
      ],
      "max_tokens" => 400,
      "temperature" => 0,
      "reasoning" => %{"enabled" => false},
      "response_format" => %{
        "type" => "json_schema",
        "json_schema" => %{
          "name" => "decision",
          "strict" => true,
          "schema" => %{
            "type" => "object",
            "properties" => %{
              "answer" => %{"type" => "string", "enum" => ids},
              "confidence" => %{"type" => "number"}
            },
            "required" => ["answer", "confidence"],
            "additionalProperties" => false
          }
        }
      }
    }
  end

  defp decide_one(conf, request, candidate) do
    ids = Enum.map(request["options"], & &1["id"])

    with {:ok, response} <-
           Http.request(conf, %{
             method: :post,
             url: conf.base_url <> "/chat/completions",
             headers: Http.auth(conf.api_key),
             json: decision_body(conf.model, request, candidate),
             timeout_ms: conf.timeout_ms
           }) do
      parse_decision(response, ids)
    end
  end

  @doc "Reads a decision response into `%{answer:, probabilities:}` (see the moduledoc)."
  @spec parse_decision(term(), [String.t()]) :: {:ok, map()} | {:error, {atom(), String.t()}}
  def parse_decision(%{"choices" => [%{"message" => %{"content" => content}} | _]}, ids)
      when is_binary(content) do
    with {:ok, %{"answer" => answer, "confidence" => confidence}} <- Jason.decode(content),
         true <- answer in ids and is_number(confidence) do
      p = min(max(confidence * 1.0, 1 / length(ids)), 0.99)
      rest = (1.0 - p) / (length(ids) - 1)

      {:ok,
       %{answer: answer, probabilities: Map.new(ids, &{&1, if(&1 == answer, do: p, else: rest)})}}
    else
      _ -> {:error, {:bad_response, "the decision is not the JSON the schema asks for"}}
    end
  end

  def parse_decision(_other, _ids),
    do: {:error, {:bad_response, "the chat response has no message content"}}

  @impl AshAcceptance.Judge.Verdicter
  def verdict(conf, request),
    do:
      OpenAICompatible.verdict(conf, request,
        max_tokens: 800,
        extra: %{"reasoning" => %{"enabled" => false}}
      )
end

defmodule Harness.Exemplar.Judge.HashEmbedder do
  @moduledoc """
  Stage 1 of the exemplar's judge (`AshAcceptance.Judge.Embedder`): a deterministic
  256-dimension hashed bag-of-words vector, no network. Recall over a few recorded checks
  needs no semantic model; the cascade fuses it with a lexical ranking regardless.
  """
  @behaviour AshAcceptance.Judge.Component
  @behaviour AshAcceptance.Judge.Embedder

  @dims 256

  @impl AshAcceptance.Judge.Component
  def configure(_opts), do: {:ok, %{}}

  @impl AshAcceptance.Judge.Component
  def identity(_conf),
    do: {:ok, %{"model" => "hashed-bow-256-v1", "digest" => nil, "runtime" => "harness"}}

  @impl AshAcceptance.Judge.Embedder
  def embed(_conf, texts, _type), do: {:ok, Enum.map(texts, &vector/1)}

  defp vector(text) do
    counts =
      ~r/[[:alnum:]]+/u
      |> Regex.scan(String.downcase(text))
      |> List.flatten()
      |> Enum.reduce(%{}, fn word, acc ->
        Map.update(acc, :erlang.phash2(word, @dims), 1.0, &(&1 + 1.0))
      end)

    for i <- 0..(@dims - 1), do: Map.get(counts, i, 0.0)
  end
end
