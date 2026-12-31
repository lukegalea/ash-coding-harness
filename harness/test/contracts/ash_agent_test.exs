defmodule Harness.Contracts.AshAgentTest do
  @moduledoc """
  The vendored `ash_agent` behaviour the harness leans on (docs/design/test-suite/contracts.md), characterised at the
  pinned commit (`vendor/PINS.md`; `Harness.Contracts.PinsTest` fails when they drift). Each test names the
  escape it stands behind:

    * `Stepper.due/3` is the derived `needs_step` calculation, at every state a run can rest in (the
      wake-up job decides nothing; `due` does, and the parked-run invariant reads it).
    * `claim_step` takes 300 000 ms unless the host says otherwise, and nothing in `Stepper.step/3` lets
      a caller say otherwise: `Harness.Execution.StepLease` is the only way a model call outlives the
      lease without being claimed again. When the vendor adds a host option this test names the
      change that makes `StepLease` deletable.
    * `Run.Changes.Wake` runs inside the invocation's transaction: what it enqueues is not visible to any
      other connection until that transaction commits (the vendor half of the lost wake-up).
    * `record_step` is fenced on `lease_epoch` and on `step_seq`: a worker whose lease was taken over, or
      that holds a stale copy of the run, is refused (the double claim is harmless only because of this).
    * What `prepare_messages/2` hands the stepper must be `%ReqLLM.Message{}` structs; the vendor fails the
      run permanently with `prepare_messages_invalid` on anything else (`Compaction.summary_message/2`
      returned a bare map for a day). The vendor's acceptance rule is pinned by reading the vendored source
      (its predicate is private, and the run's runtime cannot be swapped per test); the harness's answers
      are then held to that same rule.

  After a bump, read the ash_agent changelog, run `mix test --only contract`, then update `pins/0`.
  One database connection per test, two for the wake test; raises when the test database is not migrated.
  """
  use ExUnit.Case, async: false

  @moduletag :contract

  alias AshAgent.Invocation.Executor
  alias AshAgent.Run.Stepper
  alias Harness.Execution.{AgentVersion, Identity, Invocation, Run, StepLease}
  alias Harness.Repo
  alias Harness.TestSupport.ScriptedModel

  require Ash.Query

  @owner Identity.owner_actor()

  @doc "The commits this file was written against (`Harness.Contracts.PinsTest` compares them with vendor/PINS.md)."
  def pins, do: [ash_agent: "87abaf6c6d12ae53dd38601fc345f918f65ba302"]

  defmodule LeaseProbe do
    @moduledoc false
    # A model that records the lease the step holds while the call is in flight, then answers from the script.
    def stream_text(model, messages, opts) do
      run_id = Process.get(:contract_run_id)

      run =
        Ash.get!(Harness.Execution.Run, run_id, actor: Harness.Execution.Identity.owner_actor())

      send(
        Process.get(:contract_test_pid),
        {:lease, run.status, run.lease_expires_at, DateTime.utc_now()}
      )

      ScriptedModel.stream_text(model, messages, opts)
    end
  end

  defmodule Summariser do
    @moduledoc false
    # The compaction summariser's transport: a fixed summary, nothing reaches a network.
    def stream_text(model, messages, _opts) do
      {:ok, handle} =
        ReqLLM.StreamResponse.MetadataHandle.start_link(fn ->
          %{usage: %{input_tokens: 20, output_tokens: 10}, finish_reason: :stop}
        end)

      {:ok,
       %ReqLLM.StreamResponse{
         stream: [ReqLLM.StreamChunk.text("Goal: continue the work. Next: finish the edit.")],
         metadata_handle: handle,
         cancel: fn -> :ok end,
         model: model,
         context: ReqLLM.Context.new(messages)
       }}
    end
  end

  setup_all do
    {:ok, _} = Application.ensure_all_started(:harness)

    case Ecto.Adapters.SQL.query(Repo, "SELECT to_regclass('invocations')::text", []) do
      {:ok, %{rows: [[found]]}} when found != nil ->
        :ok

      _ ->
        raise "harness test database is not migrated (invocations missing): run `mix ecto.migrate`"
    end

    :ok
  end

  setup do
    saved =
      for key <- [Harness.AgentRuntime, StepLease, :loop, :edit_policy],
          do: {key, Application.get_env(:harness, key)}

    on_exit(fn ->
      for {key, value} <- saved do
        if value == nil,
          do: Application.delete_env(:harness, key),
          else: Application.put_env(:harness, key, value)
      end
    end)

    Application.put_env(
      :harness,
      Harness.AgentRuntime,
      saved
      |> Keyword.fetch!(Harness.AgentRuntime)
      |> Keyword.put(:req_llm, ScriptedModel)
      |> Keyword.put_new(:model, "openai:gpt-4o-mini")
    )

    root = Harness.TestTmp.dir("contracts-ash-agent")
    File.mkdir_p!(root)
    File.write!(Path.join(root, "a.txt"), "a\n")
    File.write!(Path.join(root, "b.txt"), "b\n")
    workspace_id = Ecto.UUID.generate()

    Ecto.Adapters.SQL.query!(
      Repo,
      "INSERT INTO workspaces (id, path, status) VALUES ($1,$2,$3)",
      [
        Ecto.UUID.dump!(workspace_id),
        root,
        "ready"
      ]
    )

    version = publish!("contract-ash-agent-#{System.unique_integer([:positive])}")

    on_exit(fn ->
      cleanup(version.id, workspace_id)
      File.rm_rf!(root)
    end)

    glob = fn id, pattern -> {id, "glob", %{"input" => %{"pattern" => pattern}}} end

    ScriptedModel.script!([
      {:tools, [glob.("call_a", "a.txt"), glob.("call_b", "b.txt")]},
      {:text, "SYNTHETIC: done"}
    ])

    run =
      Run
      |> Ash.create!(
        %{
          agent: version.key,
          input: "SYNTHETIC: which files are there?",
          subject_type: "Harness.Mission.Workspace",
          subject_id: workspace_id
        },
        action: :start,
        actor: @owner
      )

    %{run: run, version: version}
  end

  describe "Stepper.due/3 is the needs_step calculation" do
    test "at every state a run rests in: queued, waiting on open calls, waiting with all final, completed",
         %{run: run} do
      assert_due_matches_needs_step(run, true, "queued")

      {:ok, _} = Stepper.step(Run, run.id, actor: @owner)
      assert %{status: :waiting} = Ash.get!(Run, run.id, actor: @owner)
      assert_due_matches_needs_step(run, false, "waiting, invocations still open")

      for inv <- invocations(run),
          do: assert({:ok, :succeeded} = Executor.execute(Invocation, inv.id, actor: @owner))

      assert_due_matches_needs_step(run, true, "waiting, every invocation final")

      {:ok, _} = Stepper.step(Run, run.id, actor: @owner)
      assert %{status: :completed} = Ash.get!(Run, run.id, actor: @owner)
      assert_due_matches_needs_step(run, false, "completed")
    end

    test "a step job for a run with nothing to do ends :skipped, it never claims", %{run: run} do
      {:ok, _} = Stepper.step(Run, run.id, actor: @owner)
      before = Ash.get!(Run, run.id, actor: @owner)

      assert {:ok, :skipped} = Stepper.step(Run, run.id, actor: @owner)
      assert %{lease_epoch: epoch} = Ash.get!(Run, run.id, actor: @owner)
      assert epoch == before.lease_epoch
    end
  end

  describe "the step lease" do
    test "the vendor's claim_step takes 300 000 ms, and the host's fallback names the same number" do
      claim = Ash.Resource.Info.action(Run, :claim_step)
      lease_for = Enum.find(claim.arguments, &(&1.name == :lease_for))

      assert lease_for.default == 300_000,
             "the vendor's claim_step default moved from 300 000 ms: update Harness.Execution.StepLease's " <>
               "@vendor_default_ms and the cloud arm of config/runtime.exs (Harness.Model.Stall.step_lease_ms)"

      Application.delete_env(:harness, StepLease)
      assert StepLease.ms() == lease_for.default
    end

    test "Stepper.step/3 offers no claim option: lease_for is refused, not passed on", %{run: run} do
      assert {:error, error} = Stepper.step(Run, run.id, actor: @owner, lease_for: 1_000)

      assert Exception.message(error) =~ "lease_for",
             "step/3 no longer refuses `lease_for`: if the vendor now takes a claim option from it, " <>
               "Harness.Execution.StepLease can be replaced by that option (docs/design/step-lease.md)"

      assert %{lease_epoch: 0} = Ash.get!(Run, run.id, actor: @owner),
             "a refused step must not have claimed the run"
    end

    test "a claim through Stepper.step/3 holds the lease the host configures", %{run: run} do
      Application.put_env(:harness, StepLease, ms: 654_321)
      ScriptedModel.script!([{:text, "SYNTHETIC: done"}])

      Application.put_env(
        :harness,
        Harness.AgentRuntime,
        Keyword.put(Application.fetch_env!(:harness, Harness.AgentRuntime), :req_llm, LeaseProbe)
      )

      Process.put(:contract_run_id, run.id)
      Process.put(:contract_test_pid, self())

      {:ok, _} = Stepper.step(Run, run.id, actor: @owner)

      assert_received {:lease, :running, expires_at, observed_at}
      held = DateTime.diff(expires_at, observed_at, :millisecond)

      assert_in_delta held,
                      654_321,
                      10_000,
                      "the step held a #{held} ms lease while it called the model: StepLease no longer reaches the claim"
    end
  end

  describe "Wake runs inside the invocation's transaction" do
    test "what it enqueues is invisible to another connection until the transaction commits", %{
      run: run
    } do
      Repo.query!("DELETE FROM oban_jobs WHERE args->'primary_key'->>'id' = $1", [run.id])
      assert 0 == step_jobs(run)

      result =
        Repo.transaction(fn ->
          # What the vendor's Wake change calls from its after_action hook, in the action's transaction.
          :ok = AshAgent.Run.Enqueue.wake(Run, run.id, nil)

          inside = step_jobs(run)
          from_elsewhere = Task.async(fn -> step_jobs(run) end) |> Task.await(5_000)
          {inside, from_elsewhere}
        end)

      assert {:ok, {1, 0}} = result,
             "expected the job visible inside the transaction (1) and not from another connection (0): #{inspect(result)}"

      assert 1 == step_jobs(run), "the job must be there once the transaction has committed"
      assert 1 == Task.async(fn -> step_jobs(run) end) |> Task.await(5_000)
    end
  end

  describe "record_step is fenced" do
    setup %{run: run} do
      {:ok, claimed} = Stepper.claim(run, actor: @owner)
      assert claimed.status == :running and claimed.lease_epoch >= 1
      %{claimed: claimed}
    end

    test "a worker holding another epoch is refused, and the right epoch is accepted", %{
      claimed: claimed
    } do
      assert {:error, error} = record(claimed, epoch: claimed.lease_epoch + 1)
      assert stale?(error), "expected a stale-record refusal, got #{Exception.message(error)}"

      assert {:ok, recorded} = record(claimed, epoch: claimed.lease_epoch)
      assert recorded.status == :running
    end

    test "a stale copy of the run is refused even with the right epoch", %{
      run: run,
      claimed: claimed
    } do
      Repo.query!("UPDATE runs SET step_seq = step_seq + 3 WHERE id = $1", [
        Ecto.UUID.dump!(run.id)
      ])

      assert {:error, error} = record(claimed, epoch: claimed.lease_epoch)
      assert stale?(error), "expected a stale-record refusal, got #{Exception.message(error)}"

      fresh = Ash.get!(Run, run.id, actor: @owner)
      assert {:ok, _} = record(fresh, epoch: fresh.lease_epoch)
    end
  end

  describe "prepare_messages/2 hands the stepper %ReqLLM.Message{} structs" do
    test "the vendored stepper still rejects anything else, and says why" do
      source =
        File.read!(
          Path.join(Mix.Project.deps_paths()[:ash_agent], "lib/ash_agent/run/stepper.ex")
        )

      assert source =~ "Enum.all?(prepared, &match?(%ReqLLM.Message{}, &1))",
             "the stepper's acceptance rule for prepare_messages/2 changed: re-read it and update the oracle in this file"

      assert source =~ ~s("prepare_messages_invalid"),
             "the failure code for a rejected prepare_messages/2 answer changed: update the docs and this test"

      assert source =~ ~r/defp prepared\(\{:ok, \[_ \| _\] = prepared\} = answer\)/,
             "prepare_messages/2 may no longer answer a bare non-empty list: re-read the stepper"
    end

    test "Harness.AgentRuntime answers {:ok, [%ReqLLM.Message{}]} on a long conversation, compaction and steering on",
         %{run: run} do
      Application.put_env(
        :harness,
        Harness.AgentRuntime,
        Application.fetch_env!(:harness, Harness.AgentRuntime)
        |> Keyword.put(:req_llm, Summariser)
        |> Keyword.put(:model, "test-model")
      )

      # A window the conversation overruns, so the writer summarises and the projection inserts the summary.
      Application.put_env(:harness, :loop,
        compaction: [enabled: true, writer: true, summarise_at: 0.5, regrowth: 0.3, min_span: 1],
        context_window: 10_000
      )

      Application.put_env(:harness, :edit_policy, true)

      fired =
        for n <- 1..40 do
          answer = Harness.AgentRuntime.prepare_messages(%{id: run.id}, conversation(n))
          assert_stepper_accepts!(answer, "step #{n}")
          summarised?(elem(answer, 1))
        end

      assert Enum.any?(fired),
             "the fixture must make the summary appear in the answer at least once, or it proves nothing"
    end
  end

  # -- helpers: the stepper's acceptance rule, as the vendored source states it ------------------------

  defp assert_stepper_accepts!({:ok, [_ | _] = prepared}, label) do
    assert Enum.all?(prepared, &match?(%ReqLLM.Message{}, &1)),
           "#{label}: prepare_messages/2 answered a non-%ReqLLM.Message{} element " <>
             "(the stepper fails the run: prepare_messages_invalid): " <>
             inspect(Enum.reject(prepared, &match?(%ReqLLM.Message{}, &1)) |> Enum.take(1))
  end

  defp assert_stepper_accepts!({:fail, class, code, _reason}, label)
       when is_atom(class) and is_binary(code),
       do: flunk("#{label}: the conversation failed before the model call: #{class} #{code}")

  defp assert_stepper_accepts!(other, label),
    do:
      flunk(
        "#{label}: prepare_messages/2 answered #{inspect(other)}: the stepper fails the run (prepare_messages_invalid)"
      )

  defp summarised?(prepared) do
    Enum.any?(prepared, fn %ReqLLM.Message{content: parts} ->
      Enum.any?(
        parts,
        &(is_binary(Map.get(&1, :text)) and String.contains?(&1.text, "span_digest"))
      )
    end)
  end

  defp conversation(turns) do
    turn = fn n ->
      args = Jason.encode!(%{"input" => %{"path" => "lib/file_#{n}.ex"}})

      [
        ReqLLM.Context.user("turn #{n}: continue"),
        %ReqLLM.Message{
          role: :assistant,
          content: [ReqLLM.Message.ContentPart.text("calling read #{n}")],
          tool_calls: [ReqLLM.ToolCall.new("call_#{n}", "repo_file_read_file", args)]
        },
        ReqLLM.Context.tool_result(
          "call_#{n}",
          Jason.encode!(%{
            "value" => Jason.encode!(%{"ok" => true, "result" => String.duplicate("x", 900)})
          })
        ),
        ReqLLM.Context.assistant("done with #{n}")
      ]
    end

    [ReqLLM.Context.system("You are a coding harness.")] ++ Enum.flat_map(1..turns, turn)
  end

  # -- helpers: runs ---------------------------------------------------------------------------------

  defp assert_due_matches_needs_step(run, expected, label) do
    {:ok, due} = Stepper.due(Run, run.id, actor: @owner)
    calculated = Ash.get!(Run, run.id, actor: @owner, load: [:needs_step]).needs_step

    assert due != nil == calculated,
           "#{label}: due/3 says #{due != nil}, needs_step says #{calculated}"

    assert calculated == expected, "#{label}: needs_step is #{calculated}, expected #{expected}"
  end

  defp record(run, args) do
    run
    |> Ash.Changeset.for_update(:record_step, Map.new([{:outcome, :running} | args]),
      actor: @owner
    )
    |> Ash.update()
  end

  defp stale?(error),
    do:
      error
      |> Ash.Error.to_error_class()
      |> Map.fetch!(:errors)
      |> Enum.any?(&match?(%Ash.Error.Changes.StaleRecord{}, &1))

  defp invocations(run) do
    run_id = run.id

    Invocation
    |> Ash.Query.filter(run_id == ^run_id)
    |> Ash.Query.sort(invocation_key: :asc)
    |> Ash.read!(actor: @owner)
  end

  defp step_jobs(run) do
    %{rows: [[count]]} =
      Repo.query!(
        "SELECT count(*) FROM oban_jobs WHERE worker = $2 AND args->'primary_key'->>'id' = $1",
        [
          run.id,
          Oban.Worker.to_string(Harness.Execution.Run.AshOban.Worker.Step)
        ]
      )

    count
  end

  defp publish!(key) do
    {:ok, draft} =
      Ash.create(
        AgentVersion,
        %{
          key: key,
          instructions: "SYNTHETIC: look for files.",
          model_profile: "default",
          toolset: [%{"target" => "Harness.ToolCall.kit_glob"}],
          limits: %{
            max_steps: 20,
            max_tool_calls: 20,
            deadline: 600,
            token_budget: 100_000,
            max_repairs: 2
          },
          output_type: "string"
        },
        action: :create_draft,
        actor: @owner
      )

    {:ok, published} =
      Ash.update(draft, %{authority: %{"type" => "requester"}},
        action: :apply_publish,
        actor: @owner
      )

    published
  end

  describe "an `executing` row is taken over after its lease expired only when its tool is repeatable" do
    # This is what stands between `Oban.Lifeline` and a live tool call run twice (docs/design/test-suite/chaos.md): a rescued
    # `Worker.Execute` job runs the `:execute` action again, whose claim takes over an `executing` row only
    # when its lease has expired AND its effects snapshot says the tool may be repeated (idempotent, or
    # not open-world). The tools that can run for tens of minutes (`shell`, `run`, `test`, `diagnostics`)
    # are open-world and not idempotent, so a rescue of a live one cannot start it again; the ones that
    # are repeated (`glob`, `read`, `grep`) take milliseconds. Pure: no database.
    alias AshAgent.Effects.Effect
    alias AshAgent.Invocation.Changes.Claim
    alias AshAgent.Invocation.Target

    defp expired_row(tool, attrs \\ %{}) do
      {:ok, target} = Target.resolve("Harness.ToolCall.#{tool}")

      struct(
        Invocation,
        Map.merge(
          %{
            mode: :live,
            status: :executing,
            lease_expires_at: DateTime.add(DateTime.utc_now(), -1, :second),
            attempt_count: 1,
            effects: Effect.to_map(target.effect)
          },
          attrs
        )
      )
    end

    test "the vendor's claim takes 300 000 ms unless `lease_for` is set" do
      claim = Ash.Resource.Info.action(Invocation, :claim)
      lease_for = Enum.find(claim.arguments, &(&1.name == :lease_for))

      assert lease_for.default == 300_000,
             "the vendor's claim default moved from 300 000 ms: re-read what Harness.Execution.InvocationLease " <>
               "replaces (a call that outlives its lease is declared `outcome_unknown` by `:reconcile`)"
    end

    test "idempotent reads and searches are taken over" do
      for tool <- ~w(kit_glob kit_read kit_grep) do
        assert Claim.claimable?(expired_row(tool), DateTime.utc_now()),
               "#{tool}: an expired lease was not taken over"
      end
    end

    test "the long tools are not: shell, run, test and diagnostics are never run again behind a live first call" do
      for tool <- ~w(kit_shell kit_run kit_test kit_diagnostics) do
        refute Claim.claimable?(expired_row(tool), DateTime.utc_now()),
               "#{tool}: a row whose lease expired is now taken over; Lifeline's rescue of a live #{tool} call would run it twice " <>
                 "(re-derive `rescue_after`, docs/design/test-suite/chaos.md)"
      end
    end

    test "a row whose lease has not expired is taken over by nobody, repeatable or not" do
      for tool <- ~w(kit_glob kit_shell) do
        live =
          expired_row(tool, %{lease_expires_at: DateTime.add(DateTime.utc_now(), 300, :second)})

        refute Claim.claimable?(live, DateTime.utc_now()), "#{tool}: a live lease was taken over"
      end
    end
  end

  defp cleanup(version_id, workspace_id) do
    id = Ecto.UUID.dump!(version_id)

    for {sql, param} <- [
          {"DELETE FROM oban_jobs WHERE args->'primary_key'->>'id' IN " <>
             "(SELECT id::text FROM runs WHERE agent_version_id = $1 " <>
             "UNION SELECT id::text FROM invocations WHERE run_id IN (SELECT id FROM runs WHERE agent_version_id = $1))",
           id},
          {"DELETE FROM tool_calls WHERE run_id IN (SELECT id FROM runs WHERE agent_version_id = $1)",
           id},
          {"DELETE FROM invocations WHERE run_id IN (SELECT id FROM runs WHERE agent_version_id = $1)",
           id},
          {"DELETE FROM agent_steps WHERE run_id IN (SELECT id FROM runs WHERE agent_version_id = $1)",
           id},
          {"DELETE FROM harness_loop_compactions WHERE run_id IN (SELECT id FROM runs WHERE agent_version_id = $1)",
           id},
          {"DELETE FROM runs WHERE agent_version_id = $1", id},
          {"DELETE FROM agent_versions WHERE id = $1", id},
          {"DELETE FROM workspaces WHERE id = $1", Ecto.UUID.dump!(workspace_id)}
        ] do
      Ecto.Adapters.SQL.query(Repo, sql, [param])
    end
  end
end

