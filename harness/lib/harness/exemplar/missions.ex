defmodule Harness.Exemplar.Missions do
  @moduledoc """
  Defining, approving and starting the reconciliation mission, and turning its
  result into a proposal a person decides. The mission is this host's
  `Harness.Execution.Mission` (the `AshAgent.Mission` fragment): nothing here
  re-implements the approval, the digest or the done-condition; it only supplies the
  item (`Harness.Exemplar.Criteria`) and the glue around a run.

    * `define/3` writes the mission as a draft; `approve/2` is the person's act over the
      digest they were shown; `define_and_approve/3` does both as the owner (the one
      person this host knows);
    * `start/3` starts a run under the mission. The package refuses a mission that is a
      draft, retired or whose digest has moved since the approval; nothing here checks
      that again;
    * `finalize/2` submits the run's proposal with the run's verdict
      (`Harness.Exemplar.Proposal.submit`, a system act): the proposal's `check_status`
      is read from the verdict, and the proposal waits for a person. It does not approve
      and it does not apply.
  """

  require Ash.Query

  alias AshAgent.Mission.Approval
  alias Harness.Exemplar.{Criteria, Proposal}
  alias Harness.Execution.{Identity, Mission, Run}

  @system %{id: "exemplar-runner", type: :automation, roles: ["system"]}

  @doc "The host's system actor (`Proposal.submit`'s only permitted caller)."
  @spec system_actor() :: map()
  def system_actor, do: @system

  @doc "Writes the mission for `invoice` and `version` as a draft. Override envelope fields in `opts`."
  @spec define(map(), map(), keyword()) :: {:ok, Ash.Resource.record()} | {:error, term()}
  def define(invoice, version, opts \\ []) do
    actor = Keyword.get(opts, :actor, Identity.owner_actor())

    attrs =
      invoice
      |> Criteria.item()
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
      |> Map.merge(%{
        agent_key: version.key,
        agent_version_id: version.id,
        subject_type: Criteria.subject_type(),
        subject_id: invoice.id
      })
      |> Map.merge(Map.new(Keyword.drop(opts, [:actor])))

    Mission |> Ash.Changeset.for_create(:define, attrs, actor: actor) |> Ash.create()
  end

  @doc "A person approves `mission` over the digest they are shown (its current one)."
  @spec approve(Ash.Resource.record(), map()) :: {:ok, Ash.Resource.record()} | {:error, term()}
  def approve(mission, actor \\ Identity.owner_actor(), digest \\ nil) do
    mission
    |> Ash.Changeset.for_update(:approve, %{digest: digest || Approval.digest(mission)},
      actor: actor
    )
    |> Ash.update()
  end

  @doc "`define/3` then `approve/2`, as the owner."
  @spec define_and_approve(map(), map(), keyword()) ::
          {:ok, Ash.Resource.record()} | {:error, term()}
  def define_and_approve(invoice, version, opts \\ []) do
    with {:ok, mission} <- define(invoice, version, opts), do: approve(mission)
  end

  @doc "Starts a run under `mission` for `invoice`. `{:error, _}` when the package refuses the mission."
  @spec start(Ash.Resource.record(), map(), keyword()) ::
          {:ok, Ash.Resource.record()} | {:error, term()}
  def start(mission, invoice, opts \\ []) do
    actor = Keyword.get(opts, :actor, Identity.owner_actor())

    attrs = %{
      agent: mission.agent_key,
      input: Criteria.prompt(invoice),
      mission_id: mission.id,
      subject_type: Criteria.subject_type(),
      subject_id: invoice.id
    }

    Ash.create(Run, attrs, action: :start, actor: actor)
  end

  @doc """
  Submits the invoice's proposal with `run`'s verdict (see the moduledoc). `{:ok, proposal}`,
  `{:error, :no_proposal}` when the agent never assembled one, or the action's error.
  """
  @spec finalize(Ash.Resource.record(), String.t()) ::
          {:ok, Ash.Resource.record()} | {:error, term()}
  def finalize(run, invoice_id) do
    case Proposal
         |> Ash.Query.filter(invoice_id == ^invoice_id and state == :draft)
         |> Ash.read_one(authorize?: false) do
      {:ok, nil} ->
        {:error, :no_proposal}

      {:ok, proposal} ->
        proposal
        |> Ash.Changeset.for_update(
          :submit,
          %{
            verdict: run.verdict || %{"verdict" => "insufficient"},
            run_id: run.id,
            mission_id: run.mission_id
          },
          actor: @system
        )
        |> Ash.update()

      {:error, error} ->
        {:error, error}
    end
  end
end
