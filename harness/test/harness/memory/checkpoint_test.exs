defmodule Harness.Memory.CheckpointTest do
  @moduledoc """
  Checkpoint behaviour with fake transports (no live model — OpenAI-compatible rule):

    * a fixture run journal -> the deterministic fields (goal, changes, tests
      run, failed hypotheses, open uncertainties, next action); the journal
      holds no acceptance, so the LocalChat assist fills only that gap;
    * a failing assist -> the checkpoint is still written;
    * an unknown run -> `{:error, {:no_run, _}}`.

  The run/step fixtures are plain SQL rows, cleaned up in
  `on_exit`. Skips itself when the test database is not migrated.
  """
  use ExUnit.Case, async: false

  require Ash.Query

  alias Harness.Memory.Checkpoint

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
      body = Map.get(spec, :body, ~s({"choices":[{"message":{"content":"{}"}}]}))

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
    # status 500 would poison later tests in the file under a seed that
    # orders it first, so each test starts from the fresh default spec.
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

  # `body` is the JSON object the model returns for the assist.
  defp set_completion(body) do
    content = Jason.encode!(body)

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
    # A MAP, not Jason.encode!/1: the INSERT binds the parameter as jsonb
    # (the column's type), and the repo's Postgrex JSONB encoder re-encodes
    # anything Jason can encode — an already-encoded string becomes a jsonb
    # *string scalar*, which the Ash Map type then refuses to load and the
    # run read fails (surfaced as `no_run`). A map encodes to the object the
    # app itself writes.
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
        Keyword.get(opts, :input, "Make the canary module compile"),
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

  # A completed run: get deps (fails), write the canary file, run the suite
  # (zero exit).
  defp fixture(version_id, run_id, opts \\ []) do
    # Registered before any write: a fixture that crashes mid-way still gets
    # its partial rows deleted (a delete of missing rows is a no-op).
    on_exit(fn ->
      for {q, params} <- [
            {"DELETE FROM memory_records WHERE source_run_id = $1", [uuid(run_id)]},
            {"DELETE FROM agent_steps WHERE run_id = $1", [uuid(run_id)]},
            {"DELETE FROM runs WHERE id = $1", [uuid(run_id)]},
            {"DELETE FROM agent_versions WHERE id = $1", [uuid(version_id)]}
          ] do
        Ecto.Adapters.SQL.query!(Harness.Repo, q, params)
      end

      :ok
    end)

    insert_version(version_id)

    insert_run(version_id, run_id, opts)

    insert_step(
      run_id,
      1,
      "assistant",
      [
        part("text", %{
          "text" => "Let me get the dependencies, write the canary module, and test."
        }),
        part("tool_call", %{
          "id" => "call_1",
          "name" => "bash",
          "arguments" => Jason.encode!(%{"command" => "mix deps.get"})
        }),
        part("tool_call", %{
          "id" => "call_3",
          "name" => "write",
          "arguments" => Jason.encode!(%{"path" => "lib/harness/dev/stale_canary.ex"})
        })
      ],
      [
        part("tool_call", %{"id" => "call_1", "name" => "bash"}),
        part("tool_call", %{"id" => "call_3", "name" => "write"})
      ]
    )

    insert_step(
      run_id,
      2,
      "tool",
      [
        part("tool_result", %{
          "id" => "call_1",
          "name" => "bash",
          "content" => "mix deps.get\n** (Mix) no lockfile\nexit code: 3"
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
          "id" => "call_3",
          "name" => "write",
          "content" => "wrote lib/harness/dev/stale_canary.ex\nexit code: 0"
        })
      ],
      []
    )

    insert_step(
      run_id,
      4,
      "assistant",
      [
        part("text", %{"text" => "Now running the tests."}),
        part("tool_call", %{
          "id" => "call_2",
          "name" => "bash",
          "arguments" => Jason.encode!(%{"command" => "mix test"})
        })
      ],
      [part("tool_call", %{"id" => "call_2", "name" => "bash"})]
    )

    insert_step(
      run_id,
      5,
      "tool",
      [
        part("tool_result", %{
          "id" => "call_2",
          "name" => "bash",
          "content" => "All 42 tests, 0 failures.\n\nFinished in 8.2s\n\nexit code: 0"
        })
      ],
      []
    )

    :ok
  end

  # -- tests -------------------------------------------------------------------

  test "fills gaps with LocalChat assist, preserving the deterministic values", %{
    counter: counter
  } do
    run_id = Ecto.UUID.generate()
    version_id = Ecto.UUID.generate()
    fixture(version_id, run_id)

    set_completion(%{
      "acceptance" => "tests stable under re-run",
      "next_action" => "model value that must be ignored"
    })

    assert {:ok, record} = Checkpoint.checkpoint(run_id)

    assert record.record_type == "checkpoint"
    assert record.scope == "project"
    assert record.source_run_id == run_id
    assert record.model_identity == "fake-embed-model"
    assert record.embedding
    assert Agent.get(counter, & &1) == 1

    # The gap was filled by the model...
    assert record.claim =~ "acceptance: tests stable under re-run"
    # ...and deterministic values (goal, next action) stand against it.
    assert record.claim =~ "goal: Make the canary module compile"
    assert record.claim =~ "next_action: none (run completed)"
    assert record.claim =~ "changes: lib/harness/dev/stale_canary.ex"
    assert record.claim =~ "tests_run: mix test (exit 0)"
    assert record.claim =~ "failed_hypotheses: mix deps.get (exit 3)"
    assert record.claim =~ "open_uncertainties: none"
    refute record.claim =~ "model value that must be ignored"

    # The same fields are a row: numbered within the run, of kind completion.
    assert [row] = checkpoint_rows(run_id)

    assert %{seq: 1, kind: :completion, goal: "Make the canary module compile"} = row
    assert row.acceptance == [%{"criterion" => "tests stable under re-run"}]
    assert row.changes == [%{"path" => "lib/harness/dev/stale_canary.ex"}]
    assert row.tests_run == [%{"command" => "mix test (exit 0)"}]
    assert row.failed_hypotheses == ["mix deps.get (exit 3)"]
    assert row.open_uncertainties == []
    assert row.next_action == "none (run completed)"

    # A second checkpoint of the run is the next number, and a restart says so.
    assert {:ok, _} = Checkpoint.checkpoint(run_id, kind: :restart)
    assert [%{seq: 1}, %{seq: 2, kind: :restart}] = checkpoint_rows(run_id)
  end

  test "a failing assist still writes the checkpoint with the deterministic fields" do
    run_id = Ecto.UUID.generate()
    version_id = Ecto.UUID.generate()
    fixture(version_id, run_id)

    set_status(500)

    assert {:ok, record} = Checkpoint.checkpoint(run_id)

    assert record.claim =~ "acceptance: unknown"
    assert record.claim =~ "goal: Make the canary module compile"
    assert record.claim =~ "tests_run: mix test (exit 0)"
  end

  test "an unknown run returns :no_run" do
    assert {:error, {:no_run, run_id}} = Checkpoint.checkpoint(Ecto.UUID.generate())
    assert is_binary(run_id)
  end

  # -- helpers -----------------------------------------------------------------

  defp checkpoint_rows(run_id) do
    Harness.Checkpoint
    |> Ash.Query.filter(run_id == ^run_id)
    |> Ash.Query.sort(:seq)
    |> Ash.read!(authorize?: false)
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
