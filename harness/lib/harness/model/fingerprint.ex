defmodule Harness.Model.Fingerprint do
  @moduledoc """
  A behavioural fingerprint of each configured model, with no server change
  (engine path §6.4).

  At start and hourly, a fixed canary set is sent to the model at
  temperature 0 (16 output tokens each, thinking off), and the outputs are
  hashed together with `/v1/models`' `root` and `max_model_len`. The result
  is cached in `:persistent_term` and stamped on every model-call span
  (`harness.model.fingerprint`) and journal row.

  A changed fingerprint is confirmed by a second computation before it is
  believed (greedy decoding on a batching server is not always bit-stable);
  a confirmed change emits `[:harness, :model, :changed]` with the old and
  new values. When the OpenAI-compatible is down the fingerprint is `"unknown"`: nothing
  crashes, nothing waits.
  """
  use GenServer
  require Logger

  @refresh_ms :timer.hours(1)
  @timeout 30_000
  @unknown "unknown"

  @canaries [
    "Complete the sentence with one word: The capital of France is",
    "What is 17 + 25? Answer with the number only.",
    "Spell the word 'stone' backwards.",
    "Name the three primary colours, comma separated.",
    "Write the Elixir function head for adding two numbers.",
    "Translate 'thank you' into Spanish.",
    "What is the next prime number after 7?",
    "Say the word 'harness' in upper case."
  ]

  # --- client ----------------------------------------------------------------

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "The current fingerprint of `model_id`, or `\"unknown\"`."
  @spec current(String.t() | nil) :: String.t()
  def current(nil), do: @unknown
  def current(model_id), do: :persistent_term.get({__MODULE__, model_id}, @unknown)

  @doc "Recompute now (synchronous; for operators and tests)."
  @spec refresh() :: :ok
  def refresh do
    case Process.whereis(__MODULE__) do
      nil -> :ok
      _ -> GenServer.call(__MODULE__, :refresh, 10 * @timeout)
    end
  end

  @doc """
  Compute the fingerprint of one model. `model` is `%{id:, base_url:}` with an
  optional `:api_key`. `{:ok, fingerprint, details}` or `{:error, reason}`.
  """
  @spec compute(map()) :: {:ok, String.t(), map()} | {:error, term()}
  def compute(%{id: id, base_url: base} = model) do
    headers = auth(model)

    with {:ok, meta} <- model_meta(base, id, headers),
         {:ok, outputs} <- canary_outputs(base, id, headers) do
      digest =
        :crypto.hash(:sha256, :erlang.term_to_binary({meta, outputs}))
        |> Base.encode16(case: :lower)
        |> binary_part(0, 16)

      {:ok, "fp1:" <> digest, Map.put(meta, :canaries, length(outputs))}
    end
  rescue
    e -> {:error, e}
  end

  # --- server ------------------------------------------------------------------

  @impl true
  def init(_opts) do
    config = Application.get_env(:harness, __MODULE__, [])

    if Keyword.get(config, :enabled, false) do
      {:ok, %{models: Keyword.get(config, :models, [])}, {:continue, :refresh}}
    else
      :ignore
    end
  end

  @impl true
  def handle_continue(:refresh, state) do
    refresh_all(state)
    Process.send_after(self(), :refresh, @refresh_ms)
    {:noreply, state}
  end

  @impl true
  def handle_info(:refresh, state) do
    refresh_all(state)
    Process.send_after(self(), :refresh, @refresh_ms)
    {:noreply, state}
  end

  @impl true
  def handle_call(:refresh, _from, state) do
    refresh_all(state)
    {:reply, :ok, state}
  end

  defp refresh_all(state) do
    Enum.each(state.models, &refresh_one/1)
  end

  defp refresh_one(%{id: id} = model) do
    old = current(id)

    case compute(model) do
      {:ok, ^old, _} ->
        :ok

      {:ok, new, details} ->
        # A first fingerprint is taken as is; a change must repeat.
        confirmed? =
          old == @unknown or
            match?({:ok, ^new, _}, compute(model))

        if confirmed? do
          :persistent_term.put({__MODULE__, id}, new)

          if old != @unknown do
            :telemetry.execute(
              [:harness, :model, :changed],
              %{system_time: System.system_time()},
              %{model: id, old: old, new: new, details: details}
            )

            Logger.warning("model #{id} fingerprint changed: #{old} -> #{new}")
          end
        end

      {:error, reason} ->
        Logger.info("model #{id} fingerprint unavailable: #{inspect(reason)}")
        :persistent_term.put({__MODULE__, id}, @unknown)
    end
  end

  # --- http --------------------------------------------------------------------

  defp model_meta(base, id, headers) do
    case Req.get(base <> "/models", headers: headers, receive_timeout: @timeout, retry: false) do
      {:ok, %{status: 200, body: %{"data" => data}}} when is_list(data) ->
        entry = Enum.find(data, %{}, &(&1["id"] == id))
        {:ok, %{root: entry["root"], max_model_len: entry["max_model_len"]}}

      {:ok, %{status: status}} ->
        {:error, {:models_status, status}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp canary_outputs(base, id, headers) do
    Enum.reduce_while(@canaries, {:ok, []}, fn prompt, {:ok, acc} ->
      body = %{
        model: id,
        messages: [%{role: "user", content: prompt}],
        temperature: 0,
        max_tokens: 16,
        seed: 0,
        stream: false,
        chat_template_kwargs: %{enable_thinking: false}
      }

      case Req.post(base <> "/chat/completions",
             json: body,
             headers: headers,
             receive_timeout: @timeout,
             retry: false
           ) do
        {:ok, %{status: 200, body: %{"choices" => [%{"message" => msg} | _]}}} ->
          {:cont, {:ok, [{msg["content"], msg["reasoning_content"]} | acc]}}

        {:ok, %{status: status}} ->
          {:halt, {:error, {:canary_status, status}}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, outputs} -> {:ok, Enum.reverse(outputs)}
      error -> error
    end
  end

  defp auth(%{api_key: key}) when is_binary(key) and key != "",
    do: [{"authorization", "Bearer " <> key}]

  defp auth(_), do: []
end
