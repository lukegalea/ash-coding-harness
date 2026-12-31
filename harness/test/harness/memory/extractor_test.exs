defmodule Harness.Memory.ExtractorTest do
  @moduledoc """
  Extractor behaviour with fake transports (no live model is ever called —
  OpenAI-compatible rule):

    * a fake LocalChat adapter returning a fixed candidate JSON -> proposed
      rows, and the candidate citing a zero-exit step is promoted to
      verified (the Record `:promote` gate re-derives the evidence);
    * LocalChat failure -> `{:error, _}`, nothing written, nothing raised;
    * an empty candidate list -> `{:error, :no_candidates}`;
    * an unknown run -> `{:error, {:no_run, _}}` without a model call;
    * the run-completion hook (`Harness.Memory.CompletionHook`, the wiring
      point of `Harness.AgentRuntime`) runs the step unchanged and, on a
      completed outcome, spawns the extraction.

  The run/step fixtures are plain SQL rows (the journal is read via Ash),
  cleaned up in `on_exit`. Skips itself when the test database is not
  migrated.
  """
  use ExUnit.Case, async: false

  require Ash.Query

  alias Harness.Execution.{Identity, Run}
  alias Harness.Memory.{Embedder, Extractor, Record}

  @canary "lib/harness/dev/stale_canary.ex"

  defmodule FakeLocalChat do
    @moduledoc false
    # Req adapter: returns the canned chat-completion body (a binary, which
    # the client Jason-decodes and digs the message content out of).
    def run(request) do
      spec = Application.get_env(:harness, :memory, []) |> Keyword.get(:fake_local_chat, %{})

      if counter = spec[:counter] do
        Agent.update(counter, &(&1 + 1))
      end

      status = Map.get(spec, :status, 200)
      body = Map.get(spec, :body, ~s({"choices":[{"message":{"content":"{\"candidates\":[]}"}}]}))

      {request,
       Req.Response.new(
         status: status,
         headers: [{"content-type", "application/json"}],
         body: body
       )}
    end
  end

  defmodule FakeEmbed do
    @moduledoc false
    # Req adapter: an OpenAI-shaped embeddings answer. The embedder's
    # decoder expects the `Jason.decode/1` result as the body, so the body
    # is that tuple.
    def run(request) do
      inputs = request.body |> Jason.decode!() |> Map.fetch!("input")

      data =
        for {_, i} <- Enum.with_index(inputs) do
          vector = for n <- 1..1024, do: Float.round(0.001 * (n + 32 * i), 4)
          %{"index" => i, "embedding" => vector}
        end

      {request,
       Req.Response.new(
         status: 200,
         headers: [{"content-type", "application/json"}],
         body: {:ok, %{"data" => data}}
       )}
    end
  end

  setup_all do
    unless memory_table?() do
      raise_or_skip(
        "harness test database is not migrated (memory_records missing): run `mix ash_postgres.migrate` first"
      )
    end

    {:ok, counter} = Agent.start_link(fn -> 0 end)

    previous_memory = Application.get_env(:harness, :memory)
    previous_embed_adapter = Application.get_env(:harness, :embed_adapter)
    previous_embed_model = Application.get_env(:harness, :embed_model)

    Application.put_env(:harness, :memory,
      local_chat_url: "http://127.0.0.1:1/v1",
      local_chat_model: "chat-27b",
      local_chat_adapter: __MODULE__.FakeLocalChat,
      fake_local_chat: %{counter: counter}
    )

    Application.put_env(:harness, :embed_adapter, __MODULE__.FakeEmbed)
    Application.put_env(:harness, :embed_model, "fake-embed-model")

    # The dev canary must be loadable for the vendor digest shape to resolve.
    Code.ensure_loaded(Harness.Dev.StaleCanary)

    on_exit(fn ->
      Application.put_env(:harness, :memory, previous_memory || [])
      Application.put_env(:harness, :embed_adapter, previous_embed_adapter || [])
      Application.put_env(:harness, :embed_model, previous_embed_model || [])
      :ok
    end)

    {:ok, counter: counter}
  end

  setup %{counter: counter} do
    Agent.update(counter, fn _ -> 0 end)

    # The `:fake_local_chat` spec map is application-wide and the mutators
    # (set_status/1, set_completion/1) only add keys: a test that sets
    # status 500 would poison every later test in the file, so each test
    # starts from the fresh default spec (200, empty candidates).
    put_fake_spec(%{counter: counter})
    :ok
  end

  # -- fakes control --------------------------------------------------------

  defp get_fake_spec do
    Application.get_env(:harness, :memory, []) |> Keyword.get(:fake_local_chat, %{})
  end

  defp put_fake_spec(spec) do
    cfg = Application.get_env(:harness, :memory, [])
    Application.put_env(:harness, :memory, Keyword.put(cfg, :fake_local_chat, spec))
  end

  # `body` is the candidate JSON; it becomes the message content of the
  # chat completion the fake returns.
  defp set_completion(body) do
    content = Jason.encode!(%{"candidates" => body})

    full =
      Jason.encode!(%{
        "choices" => [%{"message" => %{"content" => content}}]
      })

    put_fake_spec(Map.put(get_fake_spec(), :body, full))
  end

  defp set_status(status) do
    put_fake_spec(Map.put(get_fake_spec(), :status, status))
  end

  # -- fixtures --------------------------------------------------------------

  defp insert(sql, params) do
    Ecto.Adapters.SQL.query!(Harness.Repo, sql, params)
  end

  # Postgrex's uuid extension takes a 16-byte binary parameter and decodes
  # rows to one; the Ash attributes speak the dashed string.
  defp uuid(nil), do: nil

  defp uuid(bin), do: Ecto.UUID.dump!(bin)

  # `SELECT id` rows are single-element lists of the 16-byte raw uuid
  # (the repo's Postgrex registry decodes uuid to binary, not dashed
  # string): unwrap the row, then let Ecto.UUID load the raw bytes.
  defp uuid_str([value | _]), do: Ecto.UUID.load!(value)

  defp jsonb_array_sql(first_index, n) do
    Enum.map_join(first_index..(first_index + n - 1), ",", fn i -> "CAST($#{i} AS jsonb)" end)
  end

  # A MAP, not pre-encoded JSON: the parts column is jsonb[] and each
  # parameter is bound as jsonb, which the repo's Postgrex encoder
  # Jason-encodes — a pre-encoded part becomes a quoted string scalar that
  # the Step's typed-map `parts` attribute cannot load.
  defp part(type, extra) do
    %{"type" => type} |> Map.merge(extra)
  end

  defp insert_version(version_id) do
    insert(
      """
      INSERT INTO agent_versions (id, key, version, instructions, model_profile, limits, content_hash, status)
      VALUES ($1,$2,$3,$4,$5,$6,$7,$8)
      """,
      # `limits` is a jsonb column bound as a jsonb parameter: pass the map,
      # not a pre-encoded string (see insert_run/3).
      [
        uuid(version_id),
        "coder-test",
        1,
        "you are a coding agent",
        "default",
        %{},
        "test-hash",
        "published"
      ]
    )
  end

  defp insert_run(version_id, run_id, opts) do
    # MAP, not Jason.encode!/1: the jsonb-typed parameter is re-encoded by the
    # repo's Postgrex JSONB encoder — a pre-encoded string becomes a jsonb
    # string scalar the Ash Map type cannot load (run reads fail as `no_run`).
    principal = %{"type" => "person", "id" => "owner"}

    insert(
      """
      INSERT INTO runs (id, run_key, agent_key, agent_version_id, input, executing_principal, status, subject_type, subject_id)
      VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9)
      """,
      [
        uuid(run_id),
        "run-#{run_id}",
        "coder-test",
        uuid(version_id),
        "Make the test suite pass",
        principal,
        "completed",
        nil,
        nil
      ]
    )
  end

  defp insert_step(run_id, seq, role, parts, tool_calls) do
    id = Ecto.UUID.generate()

    # The four scalar params (id, run_id, seq, role) occupy $1..$4, so the
    # parts start at $5.
    parts_sql =
      if parts == [],
        do: "ARRAY[]::jsonb[]",
        else: "ARRAY[" <> jsonb_array_sql(5, length(parts)) <> "]"

    calls_sql =
      if tool_calls == [],
        do: "ARRAY[]::jsonb[]",
        else: "ARRAY[" <> jsonb_array_sql(5 + length(parts), length(tool_calls)) <> "]"

    params = [uuid(id), uuid(run_id), seq, role] ++ parts ++ tool_calls

    insert(
      "INSERT INTO agent_steps (id, run_id, seq, role, parts, tool_calls) VALUES ($1,$2,$3,$4, #{parts_sql}, #{calls_sql})",
      params
    )

    id
  end

  # A completed run with: an assistant turn calling `mix test`, a zero-exit
  # tool result for it, and a failed (exit 3) tool result.
  defp fixture(version_id, run_id, opts) do
    # Registered before any write: a fixture that crashes mid-way still gets
    # its partial rows deleted (a delete of missing rows is a no-op).
    on_exit(fn ->
      for q <- [
            "DELETE FROM memory_records WHERE source_run_id = $1",
            "DELETE FROM agent_steps WHERE run_id = $1",
            "DELETE FROM runs WHERE id = $1",
            "DELETE FROM agent_versions WHERE id = $1"
          ] do
        params = if q =~ "agent_versions", do: [uuid(version_id)], else: [uuid(run_id)]
        Ecto.Adapters.SQL.query!(Harness.Repo, q, params)
      end

      :ok
    end)

    insert_version(version_id)
    insert_run(version_id, run_id, opts)

    _assistant =
      insert_step(
        run_id,
        1,
        "assistant",
        [
          part("text", %{"text" => "Let me run the test suite."}),
          part("tool_call", %{
            "id" => "call_1",
            "name" => "bash",
            "arguments" => Jason.encode!(%{"command" => "mix test"})
          })
        ],
        [part("tool_call", %{"id" => "call_1", "name" => "bash"})]
      )

    insert_step(
      run_id,
      2,
      "tool",
      [
        part("tool_result", %{
          "id" => "call_1",
          "name" => "bash",
          "content" => "All 42 tests, 0 failures.\n\nFinished in 8.2s\n\nexit code: 0"
        })
      ],
      []
    )

    insert_step(
      run_id,
      3,
      "tool",
      [
        part("tool_result", %{
          "id" => "call_2",
          "name" => "bash",
          "content" => "mix deps.get\n** (Mix) no lockfile\nexit code: 3"
        })
      ],
      []
    )

    ok_id =
      uuid_str(
        hd(
          insert("SELECT id FROM agent_steps WHERE run_id = $1 AND seq = 2", [uuid(run_id)]).rows
        )
      )

    fail_id =
      uuid_str(
        hd(
          insert("SELECT id FROM agent_steps WHERE run_id = $1 AND seq = 3", [uuid(run_id)]).rows
        )
      )

    %{ok_id: ok_id, fail_id: fail_id}
  end

  defp records_for(run_id) do
    %{rows: rows} =
      insert(
        """
        SELECT claim, record_type, verification_status, source_path, cited_digest, source_step_id, source_run_id, model_identity
        FROM memory_records WHERE source_run_id = $1 ORDER BY claim
        """,
        [uuid(run_id)]
      )

    rows
  end

  # -- tests -------------------------------------------------------------------

  test "extract writes proposed records and promotes the zero-exit step-citing candidate", %{
    counter: counter
  } do
    run_id = Ecto.UUID.generate()
    version_id = Ecto.UUID.generate()
    %{ok_id: ok_id} = fixture(version_id, run_id, [])

    set_completion([
      %{
        "claim" => "mix test passes on the harness suite",
        "record_type" => "command",
        "source_path" => @canary,
        "source_event" => Jason.encode!(%{"run_id" => run_id, "step_id" => ok_id}),
        "evidence" => "All 42 tests, 0 failures"
      },
      %{
        "claim" => "the harness test suite takes about 8 seconds",
        "record_type" => "fact",
        "source_path" => nil,
        "source_event" => nil,
        "evidence" => "Finished in 8.2s"
      }
    ])

    assert {:ok, records} = Extractor.extract(run_id)
    assert length(records) == 2
    assert Agent.get(counter, & &1) >= 1

    cited = Enum.find(records, &(&1.claim =~ "mix test passes"))
    other = Enum.find(records, &(&1.claim =~ "8 seconds"))

    # The zero-exit-citing candidate: promoted (the gate re-derives the evidence).
    assert cited.verification_status == :verified
    assert cited.verified_at
    assert cited.source_step_id == ok_id
    assert cited.source_path == @canary
    assert cited.source_run_id == run_id

    # The cited-file digest per the write-side contract
    # (Harness.Memory.Staleness.digest/2, the single source of truth shared
    # with the staleness check): the vendor shape digest when a registered
    # module owns the file, otherwise the content digest. The canary is a
    # plain (non-Ash) module, so this is the content digest.
    expected_digest =
      Harness.Memory.Staleness.digest(@canary, File.read!(@canary))

    assert cited.cited_digest == expected_digest

    # The event-less candidate stays proposed.
    assert other.verification_status == :proposed
    assert is_nil(other.verified_at)
    assert is_nil(other.source_path)
    assert is_nil(other.source_step_id)

    # Both went through the embedder (fake model identity + a vector).
    for record <- [cited, other] do
      assert record.model_identity == "fake-embed-model"
      assert record.embedding
    end

    assert length(records_for(run_id)) == 2
  end

  test "the journal digest reads provider-shaped arguments wrapped under input" do
    assistant_step = %{
      seq: 1,
      role: :assistant,
      parts: [
        %{
          "type" => "tool_call",
          "id" => "call_1",
          "name" => "run",
          "arguments" => Jason.encode!(%{"input" => %{"command" => "mix test"}})
        }
      ],
      tool_calls: []
    }

    tool_step = %{
      seq: 2,
      role: :tool,
      parts: [
        %{
          "type" => "tool_result",
          "id" => "call_1",
          "name" => "run",
          "content" => ~s({"ok":true,"result":{"exit_status":0,"output":"3 tests, 0 failures"}})
        }
      ],
      tool_calls: []
    }

    assert [_, %{tools: [tool]}] = Extractor.steps_digest([assistant_step, tool_step])
    assert tool.command == "mix test"
    assert tool.exit_code == 0

    edit_assistant = %{
      seq: 3,
      role: :assistant,
      parts: [
        %{
          "type" => "tool_call",
          "id" => "call_2",
          "name" => "apply_edit",
          "arguments" => %{"input" => %{"path" => "lib/a.ex"}}
        }
      ],
      tool_calls: []
    }

    edit_tool = %{
      seq: 4,
      role: :tool,
      parts: [
        %{
          "type" => "tool_result",
          "id" => "call_2",
          "name" => "apply_edit",
          "content" => ~s({"ok":true,"result":{"path":"lib/a.ex"}})
        }
      ],
      tool_calls: []
    }

    assert [_, %{tools: [edit]}] = Extractor.steps_digest([edit_assistant, edit_tool])
    assert edit.files == ["lib/a.ex"]
  end

  # -- exit semantics (the promotion gate's input) ---------------------------

  test "exit_code_of reads the dispatch envelope, text markers, and absence" do
    # The dispatch envelope: the exit field sits one level down in `result`.
    assert Extractor.exit_code_of(
             ~s({"ok":true,"result":{"exit_status":0,"tail":"Finished in 8.2s"}})
           ) == 0

    assert Extractor.exit_code_of(~s({"ok":true,"result":{"exit_status":1,"tail":"2 failures"}})) ==
             1

    # A failure envelope has no exit field and no text marker.
    assert Extractor.exit_code_of(~s({"ok":false,"error":"daemon down"})) == nil

    # Non-JSON results carry the marker in the text (the legacy shape).
    assert Extractor.exit_code_of("All 42 tests, 0 failures.\n\nexit code: 0") == 0
    assert Extractor.exit_code_of("mix deps.get\n** (Mix) no lockfile\nexit code: 3") == 3

    # The journal wraps the payload as {"value": "<json string>"}: the exit field is still read.
    wrapped = fn payload -> Jason.encode!(%{"value" => Jason.encode!(payload)}) end

    assert Extractor.exit_code_of(wrapped.(%{"ok" => true, "result" => %{"exit_status" => 0}})) ==
             0

    assert Extractor.exit_code_of(wrapped.(%{"ok" => true, "result" => %{"exit_status" => 2}})) ==
             2

    assert Extractor.exit_code_of(wrapped.(%{"ok" => false, "error" => "daemon down"})) == nil

    # No exit recorded is not a zero.
    assert Extractor.exit_code_of(~s({"ok":true,"result":{"count":3}})) == nil
    assert Extractor.exit_code_of("no exit recorded here") == nil
  end

  test "the gate promotes a record citing an envelope-form tool result" do
    run_id = Ecto.UUID.generate()
    version_id = Ecto.UUID.generate()
    owner = Identity.owner_actor()

    # The fixture wires the on_exit cleanup for every row of this run.
    fixture(version_id, run_id, [])

    step_id =
      insert_step(
        run_id,
        4,
        "tool",
        [
          part("tool_result", %{
            "id" => "call_9",
            "name" => "run_tests",
            "content" =>
              Jason.encode!(%{
                "ok" => true,
                "result" => %{"exit_status" => 0, "tail" => "Finished in 8.2s"}
              })
          })
        ],
        []
      )

    {:ok, record} =
      Embedder.write(
        %{
          scope: "project",
          record_type: "command",
          claim: "mix test passes in the dogfood worktree",
          source_run_id: run_id,
          source_step_id: step_id
        },
        owner
      )

    assert record.verification_status == :proposed

    assert {:ok, promoted} =
             Ash.update(record, %{evidence: step_id}, action: :promote, actor: owner)

    assert promoted.verification_status == :verified
    assert promoted.verified_at
  end

  test "the gate keeps a record whose envelope result records a non-zero exit" do
    run_id = Ecto.UUID.generate()
    version_id = Ecto.UUID.generate()
    owner = Identity.owner_actor()

    fixture(version_id, run_id, [])

    step_id =
      insert_step(
        run_id,
        4,
        "tool",
        [
          part("tool_result", %{
            "id" => "call_9",
            "name" => "run_tests",
            "content" =>
              Jason.encode!(%{
                "ok" => true,
                "result" => %{"exit_status" => 1, "tail" => "2 failures"}
              })
          })
        ],
        []
      )

    {:ok, record} =
      Embedder.write(
        %{
          scope: "project",
          record_type: "command",
          claim: "mix test fails in the dogfood worktree",
          source_run_id: run_id,
          source_step_id: step_id
        },
        owner
      )

    assert {:ok, kept} = Ash.update(record, %{evidence: step_id}, action: :promote, actor: owner)
    assert kept.verification_status == :proposed
  end

  test "a failing LocalChat returns an error and writes nothing" do
    run_id = Ecto.UUID.generate()
    version_id = Ecto.UUID.generate()
    fixture(version_id, run_id, [])

    set_status(500)

    assert {:error, {:local_chat, reason}} = Extractor.extract(run_id)
    assert reason != nil
    assert records_for(run_id) == []
  end

  test "an empty candidate list returns :no_candidates" do
    run_id = Ecto.UUID.generate()
    version_id = Ecto.UUID.generate()
    fixture(version_id, run_id, [])

    set_completion([])

    assert {:error, :no_candidates} = Extractor.extract(run_id)
    assert records_for(run_id) == []
  end

  test "an unknown run returns :no_run without touching the model" do
    assert {:error, {:no_run, run_id}} = Extractor.extract(Ecto.UUID.generate())
    assert is_binary(run_id)
  end

  test "the completion hook runs the step unchanged and extracts on completion", %{
    counter: counter
  } do
    run_id = Ecto.UUID.generate()
    version_id = Ecto.UUID.generate()
    %{ok_id: ok_id} = fixture(version_id, run_id, [])

    set_completion([
      %{
        "claim" => "mix test passes on the harness suite",
        "record_type" => "command",
        "source_path" => nil,
        "source_event" => Jason.encode!(%{"step_id" => ok_id}),
        "evidence" => "All 42 tests, 0 failures"
      }
    ])

    {:ok, run_struct} =
      Ash.read_one(
        Run
        |> Ash.Query.new()
        |> Ash.Query.filter(id == ^run_id),
        authorize?: false
      )

    result = {{:ok, :completed}, %{seq: 1}}

    out = Harness.Memory.CompletionHook.around_step(run_struct, fn -> result end)

    # The step result is preserved exactly.
    assert out == result

    # The extraction ran in a task (best effort) and wrote the record.
    assert await_records(run_id) != []
    assert Agent.get(counter, & &1) >= 1
  end

  test "the completion hook leaves memory alone for non-terminal step outcomes", %{
    counter: counter
  } do
    run_id = Ecto.UUID.generate()
    version_id = Ecto.UUID.generate()
    fixture(version_id, run_id, [])

    {:ok, run_struct} =
      Ash.read_one(
        Run
        |> Ash.Query.new()
        |> Ash.Query.filter(id == ^run_id),
        authorize?: false
      )

    out =
      Harness.Memory.CompletionHook.around_step(run_struct, fn -> {{:ok, :running}, %{seq: 1}} end)

    assert out == {{:ok, :running}, %{seq: 1}}

    Process.sleep(200)
    assert records_for(run_id) == []
    assert Agent.get(counter, & &1) == 0
  end

  # -- helpers -----------------------------------------------------------------

  defp await_records(run_id, deadline \\ 5_000, start \\ System.monotonic_time(:millisecond)) do
    records = records_for(run_id)

    if records != [] or System.monotonic_time(:millisecond) - start > deadline do
      records
    else
      Process.sleep(50)
      await_records(run_id, deadline, start)
    end
  end

  defp memory_table? do
    case Ecto.Adapters.SQL.query(Harness.Repo, "SELECT to_regclass('memory_records')") do
      {:ok, %{rows: [[nil]]}} -> false
      {:ok, _} -> true
      _ -> false
    end
  rescue
    _ -> false
  end

  # Elixir 1.20 removed ExUnit.skip/1 (skips are `:skip` tags now, set at
  # definition time — there is no runtime skip). Raise instead: a skipped
  # module still exits 0, so an unmigrated database would have let the
  # whole suite "pass" without exercising anything.
  defp raise_or_skip(msg) do
    raise msg
  end
end
