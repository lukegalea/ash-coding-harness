defmodule Harness.Bench.MissionArm do
  @moduledoc """
  The `harness-mission` bench arm: the harness arm
  (`coder-bench-wall`), but each ticket's run starts under an approved
  `Harness.Execution.Mission` built from the ticket's catalogue item
  (`Harness.Mission.Catalogue`), so the done-condition runs. That is the arm's
  single change.

  What a run under the mission gets, beside the unchanged agent version:

    * a self-check turn that lists the criteria's wording;
    * on a final answer, the deterministic checks on the worktree
      (`Harness.Mission.DoneCondition`): the ticket's check script, the whole
      test suite, and the footprint, as the evaluator (`priv/bench/evaluate.exs`)
      applies them;
    * on `not_met`, a repair turn naming the failed criteria, up to the
      version's `max_repairs` (3 on the bench versions).

  The envelope matches the plain arm: a 45-minute deadline, and call and
  token meters that never bind (`envelope/0`). The catalogue's own envelope
  (60 calls, 3 M tokens) would bind, so it is overridden here.

  The judge is off. The arm refuses to start when `HARNESS_MISSION_JUDGE` is
  set, and refuses a ticket whose criteria include one with no deterministic
  observation (that one would go to the judge, or wait on a person): loud, never
  silently skipped.

  The evaluator stays the scoring authority. The mission's verdict is recorded
  beside it (`row_extras/1`), never instead of it.
  """

  alias Harness.Mission.{Catalogue, Missions}

  # Rep 3's `harness` arm (coder-bench-wall, dev/seeds.ex): no call limit that
  # binds, 100 M tokens, the omp arms' 45-minute wall cap.
  @envelope [max_tool_calls: 10_000, max_prompt_tokens: 100_000_000, deadline: 2_700]

  @subject_type "Harness.Mission.Workspace"

  @doc "The envelope overrides: the plain arm's limits."
  @spec envelope() :: keyword()
  def envelope, do: @envelope

  @doc "Extra TSV columns the mission arm appends to a bench row."
  @spec extras_header() :: [String.t()]
  def extras_header, do: ["mission_verdict", "repairs"]

  @doc """
  The catalogue item key of `ticket_id`: `<set>/<ticket id>`, the set being the
  name of the directory above the tickets directory.
  """
  @spec item_key(String.t(), String.t()) :: String.t()
  def item_key(tickets_dir, ticket_id) do
    set = tickets_dir |> Path.dirname() |> Path.basename()
    "#{set}/#{ticket_id}"
  end

  @doc """
  `:ok` when the judge is off. `HARNESS_MISSION_JUDGE` (the switch
  `config/runtime.exs` reads) must be unset, empty or `0`.
  """
  @spec ensure_judge_off() :: :ok | {:error, :judge_enabled}
  def ensure_judge_off do
    case System.get_env("HARNESS_MISSION_JUDGE") do
      v when v in [nil, "", "0"] -> :ok
      _ -> {:error, :judge_enabled}
    end
  end

  @doc """
  `{:ok, item}` when every criterion of `item` has a deterministic observation;
  `{:error, {:judged_criteria, ids}}` naming those that have none (they would be
  judged, or wait on a person).
  """
  @spec refuse_judged(map()) :: {:ok, map()} | {:error, {:judged_criteria, [String.t()]}}
  def refuse_judged(item) do
    judged =
      for c <- item.criteria || [],
          c = AshAcceptance.AgentRun.Criterion.normalize(c),
          List.wrap(c["observe"]) == [],
          do: c["id"]

    if judged == [], do: {:ok, item}, else: {:error, {:judged_criteria, judged}}
  end

  @doc """
  Checks, before any run starts, that every ticket of `item_keys` can run
  judge-off: the judge switch is off and no criterion is judged. `:ok`, or
  `{:error, reason}` with every ticket's reason.
  """
  @spec preflight([String.t()]) :: :ok | {:error, String.t()}
  def preflight(item_keys) do
    judge_problems =
      case ensure_judge_off() do
        :ok -> []
        {:error, :judge_enabled} -> ["HARNESS_MISSION_JUDGE is set: the judge must be off"]
      end

    ticket_problems =
      for key <- item_keys,
          reason = ticket_problem(key),
          do: "#{key}: #{reason}"

    problems = judge_problems ++ ticket_problems

    if problems == [], do: :ok, else: {:error, Enum.join(problems, "; ")}
  end

  defp ticket_problem(key) do
    with {:ok, item} <- Catalogue.item(key),
         {:ok, _item} <- refuse_judged(item) do
      nil
    else
      {:error, {:judged_criteria, ids}} ->
        "criteria without a deterministic observation: #{Enum.join(ids, ", ")}"

      {:error, reason} ->
        inspect(reason)
    end
  end

  @doc """
  Define and approve the mission of `item_key` for `agent` (a published bench
  agent version key) and `workspace` (a `Harness.Mission.Workspace`), with the
  the plain arm's envelope. `{:error, reason}` when the judge is on or a criterion is
  judged.
  """
  @spec prepare(String.t(), map(), String.t()) :: {:ok, Ash.Resource.record()} | {:error, term()}
  def prepare(item_key, workspace, agent) do
    with :ok <- ensure_judge_off(),
         {:ok, item} <- Catalogue.item(item_key),
         {:ok, _item} <- refuse_judged(item) do
      Missions.define_and_approve(
        item_key,
        [agent: agent, subject_type: @subject_type, subject_id: workspace.id] ++ @envelope
      )
    end
  end

  @doc """
  The attributes of the run's `:start`: those of the unbound bench run, plus the
  mission. The run is started through the vendor action directly, as the bench
  always has, not through `Harness.Execution.Runner` (which injects retrieved
  memory into the input): missions on is the only difference.
  """
  @spec run_attrs(map(), String.t(), String.t(), map()) :: map()
  def run_attrs(mission, run_key, input, workspace) do
    %{
      agent: mission.agent_key,
      run_key: run_key,
      input: input,
      subject_type: @subject_type,
      subject_id: workspace.id,
      mission_id: mission.id
    }
  end

  @doc """
  The mission columns of a finished run's bench row: the run's last mission
  verdict (`none` when it never got one) and the repair turns it used. The
  repair count includes output-cast repairs, which the bench agent's string
  output never needs.
  """
  @spec row_extras(map()) :: [String.t()]
  def row_extras(run) do
    verdict =
      case Map.get(run, :verdict) do
        %{"verdict" => v} when is_binary(v) -> v
        %{verdict: v} when is_binary(v) -> v
        _ -> "none"
      end

    [verdict, to_string(Map.get(run, :repair_count) || 0)]
  end
end
