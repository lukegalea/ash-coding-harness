defmodule Harness.Mission.Judge.SpanLedger do
  @moduledoc """
  The acceptance judge's ledger (`AshAcceptance.Ledger`) on the telemetry span
  store: every stage-3 decision and stage-4 verdict is a span
  (`acceptance.judge.<stage>`) on the run's trace, written synchronously before
  the judge uses it, so a run's trace shows what the judge was asked and answered.

  The trace is the run's: the entry names the runs its atoms came from
  (`run_ids`), and a single run's id is its trace (`Harness.Telemetry.trace_id/1`).
  The judge calls each stage in a task of its own, so a trace bound in the caller's
  process does not reach here. An entry over several runs, or none, gets a trace
  named by its own digest, so nothing is dropped.
  """

  @behaviour AshAcceptance.Ledger
  require Logger

  @impl AshAcceptance.Ledger
  def configure(opts), do: {:ok, Map.new(opts)}

  @impl AshAcceptance.Ledger
  def record(_conf, entry) do
    now = System.os_time(:microsecond)
    encoded = :erlang.term_to_binary(entry)

    trace =
      case entry["run_ids"] do
        [run_id] -> Harness.Telemetry.trace_id(run_id)
        _ -> nil
      end ||
        :crypto.hash(:sha256, encoded) |> Base.encode16(case: :lower) |> binary_part(0, 32)

    attrs = %{
      trace_id: trace,
      span_id: :crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower),
      name: "acceptance.judge.#{entry["answer_kind"] || "entry"}",
      kind: :internal,
      start_us: now,
      end_us: now,
      status: :ok,
      attributes: json_safe(entry)
    }

    case Ash.create(Harness.Telemetry.Span, attrs, action: :record, authorize?: false) do
      {:ok, _span} ->
        :ok

      {:error, error} ->
        cause = error_cause(error)
        Logger.warning("acceptance judge ledger: could not record span (#{cause})")
        {:error, cause}
    end
  end

  @doc false
  @spec error_cause(term()) :: String.t()
  def error_cause(error) do
    type =
      case error do
        %{__struct__: module} when is_atom(module) -> inspect(module)
        _other -> "unknown"
      end

    case postgres_code(error) do
      nil -> "type=#{type}"
      code -> "type=#{type} postgres_code=#{code}"
    end
  end

  defp postgres_code(%{postgres: %{pg_code: code}}) when is_binary(code), do: code
  defp postgres_code(%{postgres: %{code: code}}) when is_binary(code), do: code

  defp postgres_code(%{errors: errors}) when is_list(errors),
    do: Enum.find_value(errors, &postgres_code/1)

  defp postgres_code(%{error: message}) when is_binary(message),
    do: postgres_code_from_text(message)

  defp postgres_code(text) when is_binary(text), do: postgres_code_from_text(text)
  defp postgres_code(_other), do: nil

  @constraint_codes %{
    "check_constraint" => "23514",
    "unique_constraint" => "23505",
    "exclusion_constraint" => "23P01",
    "foreign_key_constraint" => "23503",
    "not_null_constraint" => "23502"
  }

  defp postgres_code_from_text(text) do
    case Regex.run(~r/\(Postgrex\.Error\) ERROR ([0-9A-Z]{5})\b/, text) do
      [_, code] ->
        code

      _other ->
        case Regex.run(~r/\(([a-z_]+_constraint)\)/, text) do
          [_, kind] -> Map.get(@constraint_codes, kind)
          _other -> nil
        end
    end
  end

  defp json_safe(entry), do: entry |> Jason.encode!() |> Jason.decode!()
end
