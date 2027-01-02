defmodule Harness.Mission.SelfCheck do
  @moduledoc """
  Which self-check prompt variant a run sends, and where its judged outcomes
  are recorded.

  The self-check prompt's instruction clauses can be sent in any subset
  (`Harness.Mission.Catalogue.self_check_prompt/2`). The default is
  `check_each` alone: the clause A/B measured the two extra sentences as
  non-inferior on fourteen tickets (both variants exact on the optimise and
  calibration sides, 42/42 first-pass in each arm; see
  `docs/design/clause-ab.md`), and the owner adopted the shorter prompt on
  2026-12-12. The full prompt stays expressible by naming all three clauses.
  A bench arm selects a variant two ways: the application env
  `:harness, :self_check_clauses` (a list of clause atoms), or the
  environment `HARNESS_SELF_CHECK_CLAUSES` (comma-separated clause names).
  An unknown clause name raises: a typo'd variant must fail the run, not
  silently send the full prompt.

  When evidence recording is enabled (`:harness, :self_check_evidence_path`
  in Application env — the bench driver promotes its
  `HARNESS_SELF_CHECK_EVIDENCE` environment variable there), every judged
  criterion is
  recorded there as one JSON line — `{"clauses": [...], "case": ...,
  "outcome": ..., "criterion_version": ..., "stage": ..., "citation": ...,
  "stamp": ...}` — the
  evidence table `Harness.Induction.JudgePrompts` learns from. The stage is
  the criterion's stage (`observed`, `journeys`, `judged`); a judged row
  also carries the acceptance judge's citation validity; the stamp is the
  bench run the row belongs to (`HARNESS_BENCH_STAMP`), so pass counts
  derived from row multiplicity never mix runs.
  Recording is off unless the path is set. The write is a local sidecar of
  the done-condition step (telemetry-like); it changes nothing the vendor
  records and takes no lock.
  """

  @app_env :self_check_clauses
  @env_clauses "HARNESS_SELF_CHECK_CLAUSES"
  # What a mission sends when nothing names a variant: the clause A/B's
  # outcome tie plus the owner's adoption (docs/design/clause-ab.md).
  @default_clauses [:check_each]
  @app_env_path :self_check_evidence_path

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
    # Application env only, never the ambient System env: the bench exports
    # HARNESS_SELF_CHECK_EVIDENCE, and a mission's agent runs test suites as
    # tool calls that inherit it — a suite whose done-condition evaluates a
    # synthetic mission then appends its verdicts into the run's evidence
    # file (seen 2026-12-11: 224 rows of SYNTHETIC-1 criteria, zero real
    # ones). The bench driver promotes the env to Application env explicitly
    # (run_bench.exs, like catalogue_root), so recording stays opt-in per VM
    # and every subprocess defaults to off.
    Application.get_env(:harness, @app_env_path) || nil
  end

  @doc "Record one judged criterion, when recording is on."
  @spec record(String.t(), atom()) :: :ok
  def record(_case_id, _outcome, path \\ evidence_path())

  def record(_case_id, _outcome, nil), do: :ok

  def record(case_id, outcome, path) when is_binary(case_id) do
    write_row(
      %{
        "clauses" => clauses() |> Enum.map(&Atom.to_string/1),
        "case" => case_id,
        "outcome" => to_string(outcome),
        "criterion_version" => nil,
        "stage" => "unspecified",
        "citation" => nil,
        "stamp" => System.get_env("HARNESS_BENCH_STAMP", "")
      },
      path
    )
  end

  @doc """
  Record every criterion entry of a run's final verdict map (observed,
  journeys and judged entries alike): one evidence line per criterion, the
  case being the criterion's id (already prefixed with its catalogue path).
  A judged entry also carries its citation validity: `"ok"` when the
  acceptance judge's citations all sit inside the shortlist, `"error"`
  otherwise — the judge's citation discipline, measurable per variant.
  `repairs` is the run's repair count, recorded per row.

  The caller is the **bench driver**, after it watches a run to its terminal:
  the done-condition itself records nothing, because the done-condition runs
  inside any VM a mission's agent can reach — an agent running the harness's
  own test suites in-process would otherwise write its fixtures' verdicts
  into the run's evidence file (the 2026-12-11 contamination, twice). The
  driver is the one writer; everything else defaults to off. Recording is off
  unless a path is set.
  """
  @spec record_verdicts(map(), String.t() | nil, non_neg_integer() | nil) :: :ok
  def record_verdicts(verdict, path \\ evidence_path(), repairs \\ nil)

  def record_verdicts(_verdict, nil, _repairs), do: :ok

  def record_verdicts(verdict, path, repairs) when is_map(verdict) and is_binary(path) do
    for entry <- Map.get(verdict, "criteria", []),
        is_map(entry),
        id = Map.get(entry, "id"),
        v = Map.get(entry, "verdict"),
        is_binary(id),
        is_binary(v) do
      write_row(
        %{
          "clauses" => clauses() |> Enum.map(&Atom.to_string/1),
          "case" => id,
          "outcome" => v,
          "criterion_version" => Map.get(entry, "version"),
          "stage" => stage(entry),
          "citation" => citation(entry),
          "stamp" => System.get_env("HARNESS_BENCH_STAMP", ""),
          "repairs" => repairs
        },
        path
      )
    end

    :ok
  end

  def record_verdicts(_verdict, _path, _repairs), do: :ok

  defp write_row(row, path) do
    File.write!(path, Jason.encode!(row) <> "\n", [:append])
    :ok
  end

  defp stage(entry), do: to_string(entry["stage"] || entry["kind"] || "unknown")

  # The judged entries are `AshAcceptance.AgentRun.Judged.entry/4` maps: the
  # cascade's result list carries `citation_error` when a verdict cited
  # outside the shortlist (or a supports/contradicts that cited nothing).
  defp citation(entry) do
    case entry["judged"] do
      [result | _] when is_map(result) ->
        if result["citation_error"], do: "error", else: "ok"

      _other ->
        nil
    end
  end

  defp from_env do
    case System.get_env(@env_clauses) do
      nil -> @default_clauses
      raw -> raw |> String.split(",", trim: true) |> validate!()
    end
  end

  defp validate!(clauses) do
    names = Enum.map(clauses, &to_string/1)
    known = Harness.Mission.Catalogue.self_check_clauses()
    unknown = names -- Enum.map(known, &Atom.to_string/1)

    if names == [] or unknown != [] do
      raise ArgumentError,
            "unknown self-check clause(s) #{inspect(unknown)} — valid: #{inspect(known)}"
    end

    Enum.filter(known, &(Atom.to_string(&1) in names))
  end
end
