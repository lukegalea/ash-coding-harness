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

  alias AshAgent.Mission.Approval
  alias Harness.Execution.{AgentVersion, Identity, Mission, Runner}
  alias Harness.Mission.Catalogue

  @doc """
  Define catalogue item `key` as a mission and approve it. Options: `:agent`
  (the agent key, default `"coder"`), `:actor` (default the owner), and any
  envelope or scope attribute to override (`:max_tool_calls`, ...).
  """
  @spec define_and_approve(String.t(), keyword()) :: {:ok, Ash.Resource.record()} | {:error, term()}
  def define_and_approve(key, opts \\ []) do
    actor = Keyword.get(opts, :actor, Identity.owner_actor())
    agent = Keyword.get(opts, :agent, "coder")

    with {:ok, item} <- Catalogue.item(key),
         {:ok, version} <- published_version(agent),
         {:ok, mission} <- define(item, agent, version, opts, actor) do
      mission
      |> Ash.Changeset.for_update(:approve, %{digest: Approval.digest(mission)}, actor: actor)
      |> Ash.update()
    end
  end

  @doc """
  Start a run under `mission`. `attrs` go to the run's `start` (subject, run
  key, ...); the input defaults to the catalogue item's prompt.
  """
  @spec start(Ash.Resource.record(), map(), keyword()) :: {:ok, Ash.Resource.record()} | {:error, term()}
  def start(mission, attrs \\ %{}, opts \\ []) do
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
