defmodule Harness.Promotion.Judged do
  @moduledoc """
  The recording-only `mission.judge.admission` seam.

  The judge is always asked, exactly as `Harness.Mission.Judge.verdict/3`
  answers today, and its entry is returned unchanged. After it returns, the
  verdict is copied into one `Harness.Promotion.SeamRow` for the
  `mission.judge.admission` slot when that slot has a resident; no slot
  candidate or rule is consulted to decide, so nothing can answer in place of
  the judge in this step.

  Recording is best effort and runs off the caller's critical path with a
  bound (`:record_timeout_ms`, default #{500} ms): a slow or failed write never
  changes the verdict. A host may turn recording off with
  `config :harness, Harness.Promotion.Judged, enabled: false`; the tests also
  inject a judge for the same no-spend checks.

  The packet stores no raw evidence text: the request names the criterion,
  run and an evidence digest, and the result stores the judge's entry after
  redacting credential-shaped environment values. Thus a row can hold no more
  of the evidence than the judge saw and no secret from the harness's
  environment.
  """

  require Logger
  require Ash.Query

  alias Harness.Promotion.{SeamRow, Slot}

  @slot_key "mission.judge.admission"
  @default_timeout_ms 500

  @doc """
  Calls the judge once for `criterion` over `run` and returns its verdict
  entry. When recording is enabled, records a seam row asynchronously, bounded
  by `:record_timeout_ms`.
  """
  @spec verdict(map(), term(), keyword()) :: map()
  def verdict(criterion, run, opts \\ []) do
    entry = judge_fun().(criterion, run, opts)

    if enabled?() do
      record_bounded(criterion, run, opts, entry)
    end

    entry
  end

  @doc "The slot key this seam records into."
  @spec slot_key() :: String.t()
  def slot_key, do: @slot_key

  defp record_bounded(criterion, run, opts, entry) do
    task =
      Task.async(fn ->
        try do
          recorder().(criterion, run, opts, entry)
        rescue
          error ->
            Logger.warning("promotion judge recording failed: #{Exception.message(error)}")
            :ok
        catch
          _kind, _reason -> :ok
        end
      end)

    _ = Task.yield(task, timeout_ms()) || Task.shutdown(task, :brutal_kill)
    :ok
  end

  @doc false
  def record(criterion, run, opts, entry) do
    with {:ok, %Slot{} = slot} <- slot(),
         candidate_id when is_binary(candidate_id) <- slot.current_candidate_id do
      attrs = %{
        slot_id: slot.id,
        epoch: slot.epoch,
        seq: AshPromotion.Counters.next_seq(slot.id, slot.epoch),
        request_id: Ash.UUID.generate(),
        request: request(criterion, run, opts),
        result: result(entry),
        candidate_id: candidate_id
      }

      case Ash.create(SeamRow, attrs, action: :record, authorize?: false) do
        {:ok, _row} -> :ok
        {:error, reason} -> Logger.warning("promotion judge row refused: #{inspect(reason)}")
      end
    end

    :ok
  end

  defp slot do
    Slot
    |> Ash.Query.filter(key == ^@slot_key)
    |> Ash.read_one(authorize?: false)
  end

  defp request(criterion, run, opts) do
    %{
      "criterion_id" => criterion_id(criterion),
      "kind" => criterion_kind(criterion),
      "run_id" => run_id(run),
      "criterion" => criterion_view(criterion),
      "evidence" => evidence_view(opts[:evidence])
    }
  end

  # The judge receives the criterion and the evidence record; the row keeps the
  # criterion the judge saw (redacted) and only a digest of the evidence, never
  # its raw text.
  defp criterion_view(criterion) when is_map(criterion) do
    criterion
    |> Map.drop(["evidence", :evidence])
    |> sanitize()
  end

  defp criterion_view(_), do: nil

  defp evidence_view({:ok, record}), do: %{"present" => true, "digest" => digest(record)}
  defp evidence_view({:error, _reason}), do: %{"present" => false, "error" => "unavailable"}
  defp evidence_view(_), do: %{"present" => false}

  defp result(entry) do
    entry = sanitize(entry)

    status =
      case entry do
        %{"verdict" => verdict} when verdict in ["insufficient", "unjudged"] -> "unknown"
        _ -> "answered"
      end

    %{"status" => status, "value" => entry, "residual" => nil}
  end

  defp criterion_id(criterion) when is_map(criterion),
    do: Map.get(criterion, "id") || Map.get(criterion, :id)

  defp criterion_id(_), do: nil

  defp criterion_kind(criterion) when is_map(criterion),
    do: Map.get(criterion, "kind") || Map.get(criterion, :kind) || "judged"

  defp criterion_kind(_), do: "judged"

  defp run_id(run) when is_map(run), do: Map.get(run, :id) || Map.get(run, "id")
  defp run_id(_), do: nil

  defp digest(record) do
    base = :erlang.term_to_binary(record)
    :crypto.hash(:sha256, base) |> Base.encode16(case: :lower)
  rescue
    _ -> nil
  end

  # Recursively redact credential-shaped environment values from anything
  # that might be journaled. HARNESS_* values are included too: they are the
  # host's configuration, not the model's evidence.
  defp sanitize(term) when is_binary(term), do: redact(term)

  defp sanitize(term) when is_map(term) do
    Map.new(term, fn {key, value} -> {to_string(key), sanitize(value)} end)
  end

  defp sanitize(term) when is_list(term), do: Enum.map(term, &sanitize/1)
  defp sanitize(term) when is_tuple(term), do: term |> Tuple.to_list() |> sanitize()
  defp sanitize(term), do: term

  defp redact(text) do
    Enum.reduce(secret_values(), text, fn secret, acc ->
      String.replace(acc, secret, "[redacted]")
    end)
  end

  defp secret_values do
    for {name, value} <- System.get_env(),
        is_binary(value),
        byte_size(value) >= 6,
        Harness.Execution.ChildEnv.credential?(name) or
          Harness.Execution.ChildEnv.credential_value?(value) or
          (String.starts_with?(name, "HARNESS_") and
             Regex.match?(~r/(SECRET|TOKEN|KEY|PASSWORD|CREDENTIAL)/i, name)) do
      value
    end
    |> Enum.uniq()
    |> Enum.sort_by(&(-byte_size(&1)))
  end

  defp enabled?, do: Keyword.get(config(), :enabled, true)
  defp timeout_ms, do: Keyword.get(config(), :record_timeout_ms, @default_timeout_ms)
  defp judge_fun, do: Keyword.get(config(), :judge_fun, &Harness.Mission.Judge.verdict/3)
  defp recorder, do: Keyword.get(config(), :recorder, &__MODULE__.record/4)
  defp config, do: Application.get_env(:harness, __MODULE__, [])
end
