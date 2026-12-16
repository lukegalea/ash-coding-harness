defmodule Harness.Mission.Missions do
  @moduledoc """
  Writing and starting goal-bound missions (`Harness.Execution.Mission`) from
  the coding catalogue (`Harness.Mission.Catalogue`).

  `define_and_approve/2` defines a catalogue item as a mission for an agent's
  latest published version and approves it as the owner, a person, over the
  digest of what was defined (`AshAgent.Mission.Approval.digest/1`). In this
  one-person shop the owner who asks for the mission is the person who approves
  it; the approval still binds the digest, so a revision needs approving again.

  `start/3` starts a run under the mission through `Harness.Execution.Runner`,
  with the ticket's prompt as its input.
  """

  require Ash.Query
  require Logger

  alias AshAgent.Mission.Approval
  alias Harness.Execution.{AgentVersion, Identity, Mission, Runner}
  alias Harness.Mission.Catalogue

  @doc """
  Define catalogue item `key` as a mission and approve it. Options: `:agent`
  (the agent key, default `"coder"`), `:actor` (default the owner), and any
  envelope or scope attribute to override (`:max_tool_calls`, ...).
  """
  @spec define_and_approve(String.t(), keyword()) ::
          {:ok, Ash.Resource.record()} | {:error, term()}
  def define_and_approve(key, opts \\ []) do
    with {:ok, item} <- Catalogue.item(key) do
      define_and_approve_item(item, opts)
    end
  end

  @doc """
  The same, over an item map instead of a catalogue key — the shape
  `Harness.Mission.Delegation.child_item/3` builds for a criteria subset of a
  parent item, so a child mission is one of these with its own lock.
  """
  @spec define_and_approve_item(map(), keyword()) ::
          {:ok, Ash.Resource.record()} | {:error, term()}
  def define_and_approve_item(item, opts \\ []) do
    actor = Keyword.get(opts, :actor, Identity.owner_actor())
    agent = Keyword.get(opts, :agent, "coder")

    with {:ok, version} <- published_version(agent) do
      item
      |> define(agent, version, opts, actor)
      |> case do
        {:ok, mission} ->
          mission
          |> Ash.Changeset.for_update(:approve, %{digest: Approval.digest(mission)}, actor: actor)
          |> Ash.update()

        other ->
          other
      end
    end
  end

  @doc """
  Start a run under `mission`. `attrs` go to the run's `start` (subject, run
  key, ...); the input defaults to the catalogue item's prompt.

  When the subject is a workspace and the application declares journeys, the
  worktree's semantic manifest is written first (`Harness.Mission.Journeys.record_before/1`),
  so the done-condition can tell which journeys the change touches. If it cannot be
  written the run still starts, and its touched journeys are unknown (a person decides).
  """
  @spec start(Ash.Resource.record(), map(), keyword()) ::
          {:ok, Ash.Resource.record()} | {:error, term()}
  def start(mission, attrs \\ %{}, opts \\ []) do
    record_before(attrs)

    input =
      Map.get_lazy(attrs, :input, fn ->
        case Catalogue.item(mission.goal_item) do
          {:ok, item} -> item.prompt
          {:error, _} -> mission.goal_item
        end
      end)

    attrs
    |> Map.merge(%{input: input, agent: mission.agent_key, mission_id: mission.id})
    |> Runner.start(opts)
  end

  defp record_before(%{subject_type: type, subject_id: id})
       when type in ["Harness.Mission.Workspace", "Elixir.Harness.Mission.Workspace"] and
              is_binary(id) do
    with true <- Harness.Mission.Journeys.declared?(),
         {:ok, %{path: path}} when is_binary(path) <-
           Ash.get(Harness.Mission.Workspace, id, authorize?: false),
         {:error, reason} <- Harness.Mission.Journeys.record_before(path) do
      Logger.warning("journeys: no manifest before the change in #{path}: #{reason}")
    end

    :ok
  end

  defp record_before(_attrs), do: :ok

  defp define(item, agent, version, opts, actor) do
    attrs =
      item
      |> Map.take([
        :goal_item,
        :goal_version,
        :criteria,
        :criteria_lock,
        :max_prompt_tokens,
        :max_output_tokens,
        :max_tool_calls,
        :deadline,
        :write_scope
      ])
      |> Map.merge(%{agent_key: agent, agent_version_id: version.id})
      |> Map.merge(Map.new(Keyword.drop(opts, [:actor, :agent])))

    Mission
    |> Ash.Changeset.for_create(:define, attrs, actor: actor)
    |> Ash.create()
  end

  defp published_version(agent) do
    AgentVersion
    |> Ash.Query.filter(key == ^agent and status == :published)
    |> Ash.Query.sort(version: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read_one(authorize?: false)
    |> case do
      {:ok, nil} -> {:error, "no published version of #{inspect(agent)}"}
      other -> other
    end
  end
end
