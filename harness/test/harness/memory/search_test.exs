defmodule Harness.Memory.SearchTest do
  @moduledoc """
  Hybrid search against a real Postgres: the two legs (keyword / pgvector
  cosine), the fusion rule, scope filter, k cap, the stale annotation, and
  the rerank stage — all with deterministic inputs (hand-set unit-vector
  embeddings, fake Req adapters). No live model traffic.
  """
  use ExUnit.Case, async: false

  alias Harness.Memory.{Record, Search}
  alias Harness.Repo

  @dim 1024
  @owner_actor %{id: "owner", type: :person, roles: ["owner"]}

  # Defined before `setup`: the setup block compiles first, and an alias
  # that resolves to a not-yet-defined nested module falls back to the
  # (nonexistent) top-level name — the embedder then fails to load the
  # adapter at runtime.
  #
  # A fake embeddings endpoint: one fixed query vector for any input.
  # [1.0, 0.5, 0, ...] (1024-dim) — deterministic cosines against the
  # hand-set record embeddings.
  defmodule FakeEmbedder do
    def run(request) do
      _ = request

      body =
        Jason.encode!(%{
          "object" => "list",
          "data" => [%{"index" => 0, "embedding" => qv()}]
        })

      {request, %Req.Response{status: 200, body: body}}
    end

    def qv do
      Enum.map(0..1023, fn i -> if i == 0, do: 1.0, else: if(i == 1, do: 0.5, else: 0.0) end)
    end
  end

  # A fake reranker: ranks the candidates in REVERSE input order (a total
  # inversion of the fused order) — the strongest possible reorder, so the
  # tests assert the rerank actually drives the output.
  defmodule FakeReranker do
    def run(request) do
      docs = Jason.decode!(request.body)["documents"]

      results =
        docs
        |> Enum.with_index()
        # Score rises with input position, so the final (descending) sort
        # yields the REVERSE of the fused order — a total inversion.
        |> Enum.map(fn {_, i} -> %{"index" => i, "relevance_score" => (i + 1) * 1.0} end)

      body = Jason.encode!(%{"results" => results})

      {request, %Req.Response{status: 200, body: body}}
    end
  end

  # A reranker that fails: 500 — the search must degrade to the fused
  # scores, not the error.
  defmodule FakeRerankerFail do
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

    # The vector leg must never reach the live embedding endpoint; the
    # rerank stage is off unless a test enables it explicitly.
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

  # The test app boots against a dedicated DB (PGDATABASE_TEST). The memory
  # table is created idempotently here — the migration (P4) is the real
  # source of the DDL in production; the shape below matches it.
  defp ensure_schema do
    Repo.query!("CREATE EXTENSION IF NOT EXISTS vector")

    Repo.query!("CREATE TABLE IF NOT EXISTS memory_records (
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
       )")
  end

  defp table_exists? do
    # query!/2 returns the bare Postgrex result; query/2 the tuple.
    case Repo.query("SELECT to_regclass('public.memory_records') AS c") do
      {:ok, %{rows: [[nil]]}} -> false
      {:ok, _} -> true
      {:error, _} -> false
    end
  end

  defp unit(i) do
    Enum.map(0..(@dim - 1), fn j -> if j == i, do: 1.0, else: 0.0 end)
  end

  # Elixir 1.20 has no recursive File.rmdir: walk, remove entries, rmdir.
  defp rm_rf(dir) do
    case File.ls(dir) do
      {:ok, entries} ->
        for entry <- entries do
          path = Path.join(dir, entry)
          if File.dir?(path), do: rm_rf(path)
          File.rm(path)
        end

        File.rmdir(dir)

      {:error, _} ->
        :ok
    end
  end

  defp seed(attrs) do
    # `attrs` is a keyword list; Map.merge/2 needs maps on both sides.
    # The pinned Ash defaults `primary?` to false, so the map-form create
    # must name the action.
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

  defp ids(hits), do: Enum.map(hits, & &1.id)

  defp hit_by_id(hits, id) do
    hits
    |> Enum.find(&(&1.id == id)) ||
      raise "expected #{id} in the hits"
  end

  test "hybrid merge: keyword and vector legs fuse, scope/status/supersede filter, k caps",
       ctx do
    _ = ctx

    r1 = seed(claim: "alpha beta gamma", embedding: unit(0))
    r2 = seed(claim: "delta epsilon zeta", embedding: unit(1))
    r3 = seed(claim: "no vector alpha delta here", embedding: nil)

    # Excluded: other scope / rejected / superseded.
    excluded_scope = seed(claim: "workspace alpha delta", scope: "workspace", embedding: unit(0))

    excluded_rejected =
      seed(claim: "rejected alpha delta", verification_status: :rejected, embedding: unit(0))

    excluded_superseded =
      seed(claim: "superseded alpha delta", superseded_by: r1.id, embedding: unit(0))

    {:ok, hits} = Search.search("alpha delta", 5, "project")

    # qv = [1, 0.5, 0..]; |qv| = sqrt(1.25) = 1.118034...
    # r1: cos = 1/1.118034 = 0.894427; keyword 1/2 -> fused 0.894427
    # r2: cos = 0.5/1.118034 = 0.447214; keyword 1/2 -> fused 0.5
    # r3: no vector -> keyword 2/2 = 1.0
    assert ids(hits) == [r3.id, r1.id, r2.id]

    assert_in_delta hit_by_id(hits, r1.id).score, 1.0 / :math.sqrt(1.25), 1.0e-6
    assert_in_delta hit_by_id(hits, r2.id).score, 0.5, 1.0e-6
    assert_in_delta hit_by_id(hits, r3.id).score, 1.0, 1.0e-6

    for id <- [excluded_scope.id, excluded_rejected.id, excluded_superseded.id] do
      refute id in ids(hits)
    end

    assert Enum.all?(hits, &(&1.stale == false))
  end

  test "k caps the merged list", ctx do
    _ = ctx

    r1 = seed(claim: "alpha beta gamma", embedding: unit(0))
    r2 = seed(claim: "delta epsilon zeta", embedding: unit(1))
    r3 = seed(claim: "no vector alpha delta here", embedding: nil)

    {:ok, hits} = Search.search("alpha delta", 2, "project")

    assert ids(hits) == [r3.id, r1.id]
    assert length(hits) == 2
    _ = r2
  end

  test "scope filters both legs", ctx do
    _ = ctx

    project = seed(claim: "project alpha delta", embedding: unit(0))
    workspace = seed(claim: "workspace alpha delta", scope: "workspace", embedding: unit(0))

    {:ok, project_hits} = Search.search("alpha delta", 5, "project")
    assert ids(project_hits) == [project.id]

    {:ok, workspace_hits} = Search.search("alpha delta", 5, "workspace")
    assert ids(workspace_hits) == [workspace.id]
  end

  test "the stale flag flips when the cited file changes", ctx do
    _ = ctx

    dir = Harness.TestTmp.dir("p4_search_stale")
    File.mkdir_p!(dir)
    on_exit(fn -> rm_rf(dir) end)

    path = Path.join(dir, "cited.ex")
    File.write!(path, "def a, do: 1\n")

    record =
      seed(
        claim: "alpha delta",
        embedding: unit(0),
        source_path: path,
        cited_digest: Harness.Memory.Staleness.digest(path, File.read!(path))
      )

    {:ok, [first]} = Search.search("alpha delta", 5, "project")
    assert first.id == record.id
    assert first.stale == false

    File.write!(path, "def a, do: 1\n# touched\n")

    {:ok, [second]} = Search.search("alpha delta", 5, "project")
    assert second.id == record.id
    assert second.stale == true
  end

  test "an empty or blank query returns no hits without touching the vector leg", ctx do
    _ = ctx

    seed(claim: "alpha delta", embedding: unit(0))

    assert {:ok, []} = Search.search("", 5, "project")
    assert {:ok, []} = Search.search("   ", 5, "project")
  end

  test "rerank enabled reorders by the reranker's scores (fake transport)", ctx do
    _ = ctx

    r1 = seed(claim: "alpha beta gamma", embedding: unit(0))
    r2 = seed(claim: "delta epsilon zeta", embedding: unit(1))

    Application.put_env(:harness, :memory,
      rerank: [
        enabled: true,
        url: "http://127.0.0.1:1/v1/rerank",
        model: "fake-reranker",
        adapter: FakeReranker
      ]
    )

    {:ok, hits} = Search.search("alpha delta", 5, "project")

    # Fused order is [r1 (0.894), r2 (0.5)]; the fake reranker inverts it.
    assert ids(hits) == [r2.id, r1.id]
    assert_in_delta Enum.at(hits, 0).score, 2.0, 1.0e-9
    assert_in_delta Enum.at(hits, 1).score, 1.0, 1.0e-9
  end

  test "rerank failure degrades to the fused scores", ctx do
    _ = ctx

    r1 = seed(claim: "alpha beta gamma", embedding: unit(0))
    r2 = seed(claim: "delta epsilon zeta", embedding: unit(1))

    Application.put_env(:harness, :memory,
      rerank: [
        enabled: true,
        url: "http://127.0.0.1:1/v1/rerank",
        model: "fake-reranker",
        adapter: FakeRerankerFail
      ]
    )

    {:ok, hits} = Search.search("alpha delta", 5, "project")

    assert ids(hits) == [r1.id, r2.id]
    assert_in_delta hit_by_id(hits, r1.id).score, 1.0 / :math.sqrt(1.25), 1.0e-6
  end

  test "the memory_search tool run/1 shapes the hits for the tool layer", ctx do
    _ = ctx

    r1 =
      seed(
        claim: "alpha beta gamma",
        embedding: unit(0),
        source_path: "harness/lib/x.ex",
        source_run_id: "11111111-1111-1111-1111-111111111111",
        source_step_id: "22222222-2222-2222-2222-222222222222",
        verification_status: :verified
      )

    seed(claim: "delta epsilon zeta", embedding: unit(1))

    assert {:ok, result} =
             Search.run(%{"query" => "alpha delta", "k" => 1, "scope" => "project"})

    assert result.count == 1
    [%{count: _count, hits: [hit]} = _r] = [result]

    assert hit.id == r1.id
    assert hit.claim == "alpha beta gamma"
    assert hit.record_type == "fact"
    assert hit.source_path == "harness/lib/x.ex"
    assert hit.verification_status == "verified"

    assert hit.provenance == %{
             run_id: "11111111-1111-1111-1111-111111111111",
             step_id: "22222222-2222-2222-2222-222222222222"
           }

    assert is_float(hit.score)
    assert hit.stale == false
  end

  test "the tool run/1 rejects missing or malformed arguments", ctx do
    _ = ctx

    assert {:error, _} = Search.run(%{})
    assert {:error, _} = Search.run(%{"query" => ""})
    assert {:error, _} = Search.run(%{"query" => "x", "k" => "not-an-integer"})
  end
end
