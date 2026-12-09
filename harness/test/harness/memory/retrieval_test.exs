defmodule Harness.Memory.RetrievalTest do
  @moduledoc """
  Run-start memory injection  against a real Postgres with
  deterministic inputs: hand-set unit-vector embeddings, fake Req adapters.
  No live model traffic. Mirrors the `SearchTest` fixture pattern (schema,
  env swap, seed, delete-on-exit).
  """
  use ExUnit.Case, async: false

  alias Harness.Memory.{Record, Retrieval}
  alias Harness.Repo

  @dim 1024
  @owner_actor %{id: "owner", type: :person, roles: ["owner"]}

  # Defined before `setup` (see SearchTest for why): one fixed query vector
  # for any input — [1.0, 0.5, 0, ...] — deterministic cosines against the
  # hand-set record embeddings.
  defmodule FakeEmbedder do
    def run(request) do
      body =
        Jason.encode!(%{
          "object" => "list",
          "data" => [%{"index" => 0, "embedding" => qv()}]
        })

      {request, %Req.Response{status: 200, body: body}}
    end

    def qv do
      Enum.map(0..1023, fn i ->
        cond do
          i == 0 -> 1.0
          i == 1 -> 0.5
          true -> 0.0
        end
      end)
    end
  end

  # A failing embeddings endpoint: the injection must degrade to the input
  # unchanged, never raise into the run start.
  defmodule FakeEmbedderFail do
    def run(request) do
      {request, %Req.Response{status: 500, body: "boom"}}
    end
  end

  setup do
    ensure_schema()

    ctx = %{
      embed_adapter: Application.get_env(:harness, :embed_adapter),
      memory: Application.get_env(:harness, :memory)
    }

    Application.put_env(:harness, :embed_adapter, FakeEmbedder)
    Application.put_env(:harness, :memory, [])

    on_exit(fn ->
      Application.put_env(:harness, :embed_adapter, ctx.embed_adapter)
      Application.put_env(:harness, :memory, ctx.memory)

      if table_exists?() do
        Repo.query!("DELETE FROM memory_records")
      end
    end)

    {:ok, ctx: ctx}
  end

  defp ensure_schema do
    Repo.query!("CREATE EXTENSION IF NOT EXISTS vector")

    Repo.query!(
      "CREATE TABLE IF NOT EXISTS memory_records (
         id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
         scope text NOT NULL DEFAULT 'project',
         record_type text NOT NULL,
         claim text NOT NULL,
         source_path text,
         source_run_id uuid,
         source_step_id uuid,
         verification_status text NOT NULL DEFAULT 'proposed',
         model_identity text,
         embedding vector(#{@dim}),
         cited_digest text,
         superseded_by uuid,
         verified_at timestamptz
       )"
    )
  end

  defp table_exists? do
    case Repo.query("SELECT to_regclass('public.memory_records') AS c") do
      {:ok, %{rows: [[nil]]}} -> false
      {:ok, _} -> true
      {:error, _} -> false
    end
  end

  defp unit(i) do
    Enum.map(0..(@dim - 1), fn j -> if j == i, do: 1.0, else: 0.0 end)
  end

  defp seed(attrs) do
    attrs = Map.new(attrs)

    {:ok, record} =
      Ash.create(
        Record,
        Map.merge(%{record_type: "fact", verification_status: :proposed}, attrs),
        action: :create,
        actor: @owner_actor
      )

    record
  end

  test "a retrievable record lands in a delimited section ahead of the input" do
    seed(
      claim: "use the devenv shell to run mix test against the harness",
      source_path: "harness/README.md",
      source_run_id: "11111111-1111-1111-1111-111111111111",
      embedding: unit(1),
      model_identity: "test"
    )

    input = "How do I run the ash_agent tests?"
    out = Retrieval.injected_input(input, k: 5)

    assert String.starts_with?(out, "<project-memory")
    assert out =~ "use the devenv shell to run mix test"
    assert out =~ "harness/README.md"
    assert out =~ "run 11111111-1111-1111-1111-111111111111"
    assert out =~ "verify"

    # The original input survives verbatim, after the block.
    assert [_, "\n\n" <> ^input] = String.split(out, "</project-memory>", parts: 2)
  end

  test "an empty store and a blank input leave the input unchanged" do
    assert Retrieval.injected_input("do the thing", k: 5) == "do the thing"
    assert Retrieval.injected_input("   ", k: 5) == "   "
    assert Retrieval.injected_input(nil) == nil
  end

  test "a failed retrieval leaves the input unchanged and does not raise" do
    seed(claim: "a claim", embedding: unit(1), model_identity: "test")

    Application.put_env(:harness, :embed_adapter, FakeEmbedderFail)

    assert Retrieval.injected_input("query text", k: 5) == "query text"
  end

  test "a hit whose cited file is gone is marked stale; one with no citation is not" do
    seed(
      claim: "the old build command",
      source_path: "harness/lib/gone_after_rework.ex",
      cited_digest: "deadbeef",
      embedding: unit(2),
      model_identity: "test"
    )

    seed(claim: "a stable fact", embedding: unit(3), model_identity: "test")

    out = Retrieval.injected_input("build and facts", k: 5)

    assert out =~ "[stale] the old build command"
    assert out =~ "a stable fact"
    refute out =~ "[stale] a stable fact"
  end

  test "scope_for: mission subjects resolve, everything else falls back to project" do
    assert Retrieval.scope_for(nil, nil) == "project"
    assert Retrieval.scope_for("Some.Other.Subject", "k") == "project"
    assert Retrieval.scope_for("Harness.Mission.Mission", "") == "project"
    # A mission key with no row: no workspace, no crash.
    assert Retrieval.scope_for("Harness.Mission.Mission", "no-such-mission") == "project"
  end
end
