defmodule Harness.TelemetryTest do
  @moduledoc """
  The telemetry spine (engine path §2.1): events emitted inside a run's step
  carry the run's trace id, nest under the step, and model calls fill their
  journal row's usage. Plus the pure scorecard, and the llm_db overlay.

  Raises (not skips) when the test database is not migrated.
  """
  use ExUnit.Case, async: false

  alias Harness.Telemetry
  alias Harness.Telemetry.{Scorecard, Writer}

  @owner Harness.Execution.Identity.owner_actor()

  setup_all do
    case Ecto.Adapters.SQL.query(Harness.Repo, "SELECT to_regclass('telemetry_spans')") do
      {:ok, %{rows: [[nil]]}} -> raise "test database not migrated (telemetry_spans missing)"
      {:ok, _} -> :ok
    end

    Telemetry.attach()
    :ok
  end

  defp fake_run do
    %{id: Ecto.UUID.generate(), agent_key: "coder-bench", step_seq: 3, traceparent: nil}
  end

  defp cleanup(trace) do
    on_exit(fn ->
      Ecto.Adapters.SQL.query!(Harness.Repo, "DELETE FROM telemetry_spans WHERE trace_id = $1", [
        trace
      ])
    end)
  end

  defp req_llm_call(caller, usage) do
    meta = %{
      request_id: "req-#{System.unique_integer([:positive])}",
      provider: :openai,
      model: %{id: "local-coder/qwen3.8-27b"},
      extra_metadata: %{caller: caller}
    }

    :telemetry.execute([:req_llm, :request, :start], %{system_time: System.system_time()}, meta)
    Process.sleep(2)

    :telemetry.execute(
      [:req_llm, :request, :stop],
      %{
        duration: System.convert_time_unit(2, :millisecond, :native),
        system_time: System.system_time()
      },
      Map.merge(meta, %{
        finish_reason: :tool_calls,
        usage: usage,
        streaming: %{time_to_first_chunk: System.convert_time_unit(1, :millisecond, :native)}
      })
    )
  end

  test "trace ids: from a traceparent, else the run's uuid" do
    assert Telemetry.trace_id(%{
             traceparent: "00-" <> String.duplicate("a", 32) <> "-0123456789abcdef-01"
           }) ==
             String.duplicate("a", 32)

    id = Ecto.UUID.generate()
    assert Telemetry.trace_id(%{id: id, traceparent: nil}) == String.replace(id, "-", "")
    assert Telemetry.run_id_of_caller("run:#{id}:4") == id
    assert Telemetry.run_id_of_caller("bench") == nil
  end

  test "events inside a step carry the run's trace id and nest under the step" do
    run = fake_run()
    trace = Telemetry.trace_id(run)
    cleanup(trace)

    :telemetry.span([:ash_agent, :run, :step], %{run: run, agent_version: nil}, fn ->
      req_llm_call("run:#{run.id}:4", %{input_tokens: 1000, output_tokens: 50, cached_tokens: 800})

      :telemetry.execute(
        [:ash, :domain, :action, :start],
        %{system_time: System.system_time()},
        %{
          domain: Harness.Domain,
          resource: Harness.ToolCall,
          resource_short_name: :tool_call,
          action: :read_file
        }
      )

      :telemetry.execute(
        [:ash, :domain, :action, :stop],
        %{duration: 1000, system_time: System.system_time()},
        %{
          domain: Harness.Domain,
          resource: Harness.ToolCall,
          resource_short_name: :tool_call,
          action: :read_file
        }
      )

      {{:ok, :completed}, %{run: run, agent_version: nil, result: {:ok, :completed}}}
    end)

    # Outside any step, nothing binds a trace: an Ash event is dropped.
    :telemetry.execute([:ash, :domain, :read, :start], %{system_time: System.system_time()}, %{
      domain: Harness.Domain
    })

    :telemetry.execute(
      [:ash, :domain, :read, :stop],
      %{duration: 1, system_time: System.system_time()},
      %{domain: Harness.Domain}
    )

    Writer.flush()
    spans = Scorecard.spans(trace)

    assert length(spans) == 3
    assert Enum.all?(spans, &(&1.trace_id == trace))

    step = Enum.find(spans, &String.starts_with?(&1.name, "invoke_agent"))
    model = Enum.find(spans, &String.starts_with?(&1.name, "chat "))
    tool = Enum.find(spans, &String.starts_with?(&1.name, "ash.action"))

    assert step.parent_span_id == nil
    assert model.parent_span_id == step.span_id
    assert tool.parent_span_id == step.span_id
    assert model.kind == :client
    assert model.attributes["gen_ai.usage.cache_read.input_tokens"] == 800
    assert model.attributes["gen_ai.response.finish_reasons"] == ["tool_calls"]
    assert step.attributes["harness.run_id"] == run.id
  end

  test "a model call's stop event fills its journal row" do
    run = fake_run()
    caller = "run:#{run.id}:1"
    cleanup(Telemetry.trace_id(run))

    {:ok, row} =
      Ash.create(Harness.ModelCall, %{caller: caller, model: "m", input: []},
        action: :open,
        actor: @owner
      )

    on_exit(fn ->
      Ecto.Adapters.SQL.query!(Harness.Repo, "DELETE FROM model_calls WHERE id = $1", [
        Ecto.UUID.dump!(row.id)
      ])
    end)

    req_llm_call(caller, %{
      input_tokens: 500,
      output_tokens: 20,
      cached_tokens: 400,
      reasoning_tokens: 7
    })

    Writer.flush()

    {:ok, row} = Ash.get(Harness.ModelCall, row.id, actor: @owner)
    assert row.finish_reason == "tool_calls"
    assert row.usage.cached_tokens == 400
    assert row.usage.reasoning_tokens == 7
    assert row.ttft_us == 1000
    assert is_integer(row.duration_us)
    assert row.fingerprint == "unknown"
  end

  test "the scorecard: cache hits, growth, repeats, reads before edit, untraced time" do
    s = fn name, a, b, attrs ->
      %{name: name, start_us: a, end_us: b, status: :ok, attributes: attrs}
    end

    spans = [
      s.("invoke_agent x", 0, 400, %{}),
      s.("chat m", 10, 300, %{
        "gen_ai.usage.input_tokens" => 100,
        "gen_ai.usage.cache_read.input_tokens" => 0
      }),
      s.("invoke_agent x", 600, 1000, %{}),
      s.("chat m", 610, 900, %{
        "gen_ai.usage.input_tokens" => 300,
        "gen_ai.usage.cache_read.input_tokens" => 270
      })
    ]

    calls = [
      %{tool: "read_file", args: "a", duration_ms: 0},
      %{tool: "read_file", args: "a", duration_ms: 0},
      %{tool: "ash_edit", args: "b", duration_ms: 0}
    ]

    card = Scorecard.compute(spans, calls)

    assert card.cache_hit_ratio == 0.675
    assert card.context_growth == %{first: 100, last: 300, max: 300, per_call: 200}
    assert card.repeated_calls == 1
    assert card.reads_before_first_edit == 2
    assert card.edited?
    assert card.wall_us == 1000
    assert card.untraced_us == 200
    assert card.untraced_share == 0.2
  end

  test "the registry reads the local-OpenAI-compatible overlay from llm_db" do
    entry = Harness.Model.Registry.entry("local-coder/qwen3.8-27b")
    assert entry.context == 262_144
    assert entry.tools?
    assert entry.fingerprint == "unknown"
    assert is_binary(entry.declared_revision)
  end
end
