defmodule Fixture.Ask do
  @moduledoc """
  The ontology-only asker: one `AshAgent` run per competency question, over the
  fixture's model, with nothing but the overlay to go on.

    1. **Version.** The asker's agent version is built from the regenerated overlay alone
       (`Fixture.Ask.Overlay`): its toolset is the primary read of every type whose kind
       is not landing, and its instructions describe those types and how to answer
       (`Fixture.Ask.Answer`). The same overlay gives the same content, so the same
       published version; a different one publishes a new version.
    2. **Asker.** The grading step provisions the asker's read grant in the tenant
       (`Fixture.Grants.provision_asker/1`) and makes a person who holds it. The lint
       (`Fixture.Asker.lint/4`) must pass before any question is asked: every question
       type has an offered read and no other type has one. A type the asker cannot read
       stops the task; it never looks like a gap in the data.
    3. **One run per question**, started as that person in `:eval` mode on the pinned
       version. The task takes each step itself (`AshAgent.Run.Stepper.step/3`) until the
       run is completed, failed, cancelled or waiting; a run that waits is not answered.
    4. **Evidence.** Each read the run made that succeeded is run again as the asker
       (`Fixture.Ask.Evidence`), and the source keys of the rows it returned are the
       run's `refs`: a row read gives the page the model was shown, a count or an
       aggregate the rows it was computed over.
    5. **Record.** One `AshAcceptance.AgentRun` per question (`record/4`).

  An answer is not passed on when nothing the run read could back it: no read at all, or
  only reads that returned no row for an answer that is not empty, or a gap the run
  never tried to read for (no call to an offered tool). The record then holds a `failed`
  gap in its place, and a failing `read_backed` check that keeps what the model said.
  `read_backed` passing says only that the answer could rest on the run's reads, never
  that it is right: that is the grader's, against the key. Every run's rows are the grading step's machinery and are written
  with `authorize?: false`.
  """

  alias AshAgent.Run.{Journal, Stepper, Toolset}
  alias Fixture.Ask.{Evidence, Overlay}
  alias Fixture.Execution.{AgentVersion, Invocation, Run, Runtime}

  require Ash.Query

  @agent_key "fixture.asker"
  @output_type "Fixture.Ask.Answer"
  @limits %{
    "max_steps" => 8,
    "max_tool_calls" => 16,
    "deadline" => 600,
    "token_budget" => 60_000,
    "max_repairs" => 2
  }
  # Steps the task drives for one run at most. The version's limits end a run long
  # before this; it guards the task against a run that never stops asking for a step.
  @max_driven 64
  @final [:completed, :failed, :cancelled, :waiting]

  @doc "The asker agent's key."
  @spec agent_key() :: String.t()
  def agent_key, do: @agent_key

  @doc "A run's bounds, as the version holds them."
  @spec limits() :: map()
  def limits, do: @limits

  @doc "The asker version's content for the overlay `document`."
  @spec version_content(map()) :: map()
  def version_content(document) do
    %{
      key: @agent_key,
      label: "Ontology asker",
      instructions: Overlay.instructions(document),
      model_profile: Runtime.profile(),
      toolset: Overlay.toolset(document),
      limits: @limits,
      output_type: @output_type
    }
  end

  @doc """
  The published asker version for `document`: the one already published with the same
  content, or a new one, drafted and published now.
  """
  @spec ensure_version!(map()) :: Ash.Resource.record()
  def ensure_version!(document) do
    content = version_content(document)

    hash =
      content
      |> Map.update!(:toolset, &AshAgent.AgentVersion.Definition.toolset/1)
      |> AshAgent.AgentVersion.Definition.content_hash()

    AgentVersion
    |> Ash.Query.filter(key == ^@agent_key and content_hash == ^hash and status == :published)
    |> Ash.read_one!(authorize?: false)
    |> case do
      nil ->
        AgentVersion
        |> Ash.Changeset.for_create(:create_draft, content, authorize?: false)
        |> Ash.create!()
        |> Ash.Changeset.for_update(:apply_publish, %{}, authorize?: false)
        |> Ash.update!()

      version ->
        version
    end
  end

  @doc """
  Everything a question needs, for the tenant of `place`
  (`%{organization_id, business_unit_id}`): the overlay, the published version, the asker
  with its grant, its toolset and its tool context.

  `{:error, findings}` when the lint fails (`Fixture.Asker.lint/4`), or the overlay
  names a module this VM has not loaded.
  """
  @spec prepare(map(), map()) :: {:ok, map()} | {:error, term()}
  def prepare(%{organization_id: tenant} = place, document \\ Overlay.regenerate()) do
    with {:ok, types} <- Overlay.question_types(document) do
      Fixture.Grants.provision_asker(tenant)
      asker = Fixture.Grants.asker(place)
      version = ensure_version!(document)
      toolset = Toolset.build(version, asker, tenant)

      case Fixture.Asker.lint(types, toolset, asker, tenant) do
        :ok ->
          {:ok,
           %{
             document: document,
             version: version,
             asker: asker,
             tenant: tenant,
             toolset: toolset,
             context: Fixture.Asker.context(asker, tenant)
           }}

        {:error, findings} ->
          {:error, {:lint, findings}}
      end
    end
  end

  @doc """
  Asks `question` (`%{"id" => id, "text" => realised text}`) with `setup` (`prepare/2`).
  Returns `{record, run}`: the `AshAcceptance.AgentRun` and the run row it was read from.

  `opts`: `:before_step`, a function called with the run before each step, which returns
  `:ok` or `{:stop, reason}` (the task's cost cap); `:cap`, the evidence cap.
  """
  @spec ask(map(), map(), keyword()) :: {AshAcceptance.AgentRun.t(), Ash.Resource.record()}
  def ask(setup, %{"text" => text} = _question, opts \\ []) do
    run =
      Run
      |> Ash.Changeset.for_create(
        :start,
        %{agent: @agent_key, agent_version_id: setup.version.id, input: text, mode: :eval},
        actor: setup.asker,
        tenant: setup.tenant
      )
      |> Ash.create!()

    run = drive(run, setup.tenant, Keyword.get(opts, :before_step, fn _run -> :ok end), 0)
    {record(run, setup, Keyword.get(opts, :cap, Evidence.cap())), run}
  end

  @doc "The tokens `run` has used: `%{input, output}`."
  @spec usage(Ash.Resource.record()) :: %{input: non_neg_integer(), output: non_neg_integer()}
  def usage(run), do: %{input: run.prompt_tokens_used || 0, output: run.output_tokens_used || 0}

  # --- the run ------------------------------------------------------------

  defp drive(run, tenant, before_step, driven) do
    run = reload(run, tenant)

    cond do
      run.status in @final ->
        run

      driven >= @max_driven ->
        cancel(run, tenant)

      true ->
        case before_step.(run) do
          :ok ->
            {:ok, _outcome} = Stepper.step(Run, run.id, machinery(tenant))
            drive(run, tenant, before_step, driven + 1)

          {:stop, _reason} ->
            cancel(run, tenant)
        end
    end
  end

  defp cancel(run, tenant) do
    run
    |> Ash.Changeset.for_update(:request_cancel, %{}, machinery(tenant))
    |> Ash.update!()
    |> reload(tenant)
  end

  defp reload(run, tenant), do: Ash.get!(Run, run.id, machinery(tenant))

  defp machinery(tenant), do: [tenant: tenant, authorize?: false]

  # --- the record -----------------------------------------------------------

  @doc """
  The `AshAcceptance.AgentRun` of a finished `run`: its answer, every tool call the model
  made, the source keys its successful reads returned (run again: `Fixture.Ask.Evidence`),
  and two probe checks, `read_backed` and `evidence`. The record's `refs` are what an
  answer may cite, not what it cites: the citations are the answer's own `refs`.
  """
  @spec record(Ash.Resource.record(), map(), pos_integer()) :: AshAcceptance.AgentRun.t()
  def record(run, setup, cap \\ Evidence.cap()) do
    calls = calls(run, setup)
    evidence = Evidence.collect(calls, setup.toolset, setup.context, cap)
    said = said(run)
    {answer, grounded} = grounded(said, evidence, calls)

    AshAcceptance.AgentRun.new!(%{
      "id" => run.id,
      "agent" => @agent_key,
      "version" => to_string(setup.version.version),
      "status" => to_string(run.status),
      "step_count" => run.step_count,
      "budget_exhausted" => run.blocked_on == :budget,
      "answer" => answer,
      "tool_calls" => calls,
      "invocations" => invocations(run, setup.tenant),
      "records" => [],
      "refs" => evidence.keys,
      "checks" => [grounded, evidence_check(answer, evidence)]
    })
  end

  defp said(%{status: :completed, output: %{"value" => value}}) when is_map(value), do: value
  defp said(_run), do: nil

  # `read_backed` is a precondition, not a verdict: it says the answer could rest on what
  # the run read, never that it is right. Correctness is the grader's, against the key.
  defp grounded(nil, _evidence, _calls),
    do: {nil, check("read_backed", 1, %{"reason" => "the run gave no answer"})}

  defp grounded(%{"answer" => nil} = gap, evidence, calls) do
    case offered_calls(calls) do
      0 ->
        failed(gap, "a gap the run never tried to read for", evidence)

      tried ->
        {gap, check("read_backed", 0, %{"reads" => evidence.reads, "tried" => tried})}
    end
  end

  defp grounded(said, %{reads: 0} = evidence, _calls),
    do: failed(said, "the answer rests on no read the run made", evidence)

  defp grounded(said, evidence, _calls) do
    if evidence.rows > 0 or empty?(said["answer"]) do
      {said, check("read_backed", 0, %{"reads" => evidence.reads, "rows" => evidence.rows})}
    else
      failed(said, "the answer rests on reads that returned no row", evidence)
    end
  end

  defp failed(said, reason, evidence) do
    {%{"answer" => nil, "refs" => [], "gap" => "failed"},
     check("read_backed", 1, %{
       "reason" => reason,
       "reads" => evidence.reads,
       "rows" => evidence.rows,
       "said" => said
     })}
  end

  # Calls the model made to a tool the version offers, whatever their result: a gap is
  # backed by having tried, a failed or empty read included.
  defp offered_calls(calls), do: Enum.count(calls, &(&1["target"] != nil))

  defp empty?(value), do: value in [0, [], "", %{}]

  defp evidence_check(answer, evidence) do
    cited = (answer && answer["refs"]) || []
    unconfirmed = Enum.uniq(cited) -- evidence.keys

    exit =
      if unconfirmed == [] and evidence.errors == [] and not evidence.capped, do: 0, else: 1

    check("evidence", exit, %{
      "reads" => evidence.reads,
      "rows" => evidence.rows,
      "capped" => evidence.capped,
      "cited" => length(cited),
      "unconfirmed" => unconfirmed,
      "errors" => evidence.errors,
      "refs_sha256" => Evidence.digest(evidence.keys)
    })
  end

  defp check(id, exit, output),
    do: %{"id" => id, "kind" => "probe", "exit" => exit, "output" => Jason.encode!(output)}

  defp calls(run, setup) do
    {:ok, steps} = Journal.steps(run, machinery(setup.tenant))
    {:ok, messages} = Journal.messages(run.input, steps)
    seqs = Journal.call_seqs(steps)

    results =
      for %{role: :tool, tool_call_id: id} = message <- messages,
          into: %{},
          do: {id, Enum.map_join(message.content, &(&1.text || ""))}

    for %{role: :assistant, tool_calls: [_ | _] = tool_calls} <- messages,
        call <- tool_calls do
      name = ReqLLM.ToolCall.name(call)
      tool = Toolset.lookup(setup.toolset, name)

      %{
        "name" => name,
        "target" => tool && tool.target,
        "args" => ReqLLM.ToolCall.args_map(call),
        "ok" => ok?(results[call.id]),
        "step" => seqs[call.id]
      }
    end
  end

  # A tool result is a success when it is JSON and not an error object, the shape every
  # refusal and failure takes (`AshAi.ToolLoop`, `AshAgent.Run.Toolset.refusal/1`).
  defp ok?(nil), do: false

  defp ok?(text) do
    case Jason.decode(text) do
      {:ok, %{"error" => _}} -> false
      {:ok, %{"code" => _}} -> false
      {:ok, _value} -> true
      {:error, _} -> false
    end
  end

  defp invocations(run, tenant) do
    Invocation
    |> Ash.Query.filter(run_id == ^run.id)
    |> Ash.read!(machinery(tenant))
    |> Enum.map(&%{"target" => &1.target, "status" => to_string(&1.status)})
  end
end
