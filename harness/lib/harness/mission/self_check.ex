defmodule Harness.Mission.SelfCheck do
  @moduledoc """
  Which self-check prompt variant a run sends, and where its judged outcomes
  are recorded.

  The self-check prompt's instruction clauses can be sent in any subset
  (`Harness.Mission.Catalogue.self_check_prompt/2`). The default is all
  three — the prompt as written. A bench arm selects a variant two ways:
  the application env `:harness, :self_check_clauses` (a list of clause
  atoms), or the environment `HARNESS_SELF_CHECK_CLAUSES` (comma-separated
  clause names). An unknown clause name raises: a typo'd variant must fail
  the run, not silently send the full prompt.

  When `HARNESS_SELF_CHECK_EVIDENCE` names a file, every judged criterion is
  recorded there as one JSON line — `{"clauses": [...], "case": ..., "outcome":
  ...}` — the evidence table `Harness.Induction.JudgePrompts` learns from.
  Recording is off unless the path is set. The write is a local sidecar of
  the done-condition step (telemetry-like); it changes nothing the vendor
  records and takes no lock.
  """

  @app_env :self_check_clauses
  @env_clauses "HARNESS_SELF_CHECK_CLAUSES"
  @app_env_path :self_check_evidence_path
  @env_path "HARNESS_SELF_CHECK_EVIDENCE"

  @doc "The selected clause subset, in the renderer's declared order."
  @spec clauses() :: [atom()]
  def clauses do
    case Application.get_env(:harness, @app_env) do
      clauses when is_list(clauses) -> validate!(clauses)
      _other -> from_env()
    end
  end

  @doc "The evidence file's path, or `nil` when recording is off."
  @spec evidence_path() :: String.t() | nil
  def evidence_path do
    Application.get_env(:harness, @app_env_path) || System.get_env(@env_path) || nil
  end

  @doc "Record one judged criterion, when recording is on."
  @spec record(String.t(), atom()) :: :ok
  def record(_case_id, _outcome, path \\ evidence_path())

  def record(_case_id, _outcome, nil), do: :ok

  def record(case_id, outcome, path) when is_binary(case_id) do
    line =
      Jason.encode!(%{
        "clauses" => clauses() |> Enum.map(&Atom.to_string/1),
        "case" => case_id,
        "outcome" => to_string(outcome)
      })

    File.write!(path, line <> "\n", [:append])
    :ok
  end

  @doc """
  Record every criterion entry of a staged verdict map (observed, journeys
  and judged entries alike): one evidence line per criterion, case
  `<mission key>/<criterion id>`. Recording is off unless a path is set.
  """
  @spec record_verdicts(String.t(), map(), String.t() | nil) :: :ok
  def record_verdicts(mission_key, verdict, path \\ evidence_path())

  def record_verdicts(_mission_key, _verdict, nil), do: :ok

  def record_verdicts(mission_key, verdict, path)
      when is_map(verdict) and is_binary(mission_key) do
    for entry <- Map.get(verdict, "criteria", []),
        is_map(entry),
        id = Map.get(entry, "id"),
        v = Map.get(entry, "verdict"),
        is_binary(id),
        is_binary(v) do
      record("#{mission_key}/#{id}", String.to_atom(v), path)
    end

    :ok
  end

  def record_verdicts(_mission_key, _verdict, _path), do: :ok

  defp from_env do
    case System.get_env(@env_clauses) do
      nil -> Harness.Mission.Catalogue.self_check_clauses()
      raw -> raw |> String.split(",", trim: true) |> Enum.map(&String.to_atom/1) |> validate!()
    end
  end

  defp validate!(clauses) do
    known = Harness.Mission.Catalogue.self_check_clauses()

    unless clauses != [] and Enum.all?(clauses, &(&1 in known)) do
      raise ArgumentError,
            "unknown self-check clause(s) #{inspect(clauses -- known)} — valid: #{inspect(known)}"
    end

    Enum.filter(known, &(&1 in clauses))
  end
end
