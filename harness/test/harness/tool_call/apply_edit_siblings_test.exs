defmodule Harness.ToolCall.ApplyEditSiblingsTest do
  @moduledoc """
  Sibling `apply_edit` calls through the real dispatch (,
  ): the governed invocation's key reaches the kit, so two calls of
  one model turn on one file, both carrying the digest of the one read, both
  land — and the journal's own argument record does not carry the key.

  Run and workspace rows are plain SQL fixtures, as in `ActionsTest`; the nil
  actor makes the journal write fail its policy and be swallowed, which is the
  contract under test elsewhere.
  """

  use ExUnit.Case, async: false

  alias AshAgentTools.Kit
  alias Harness.ToolCall.Actions

  defmodule FakeContext do
    defstruct actor: nil, tenant: nil
  end

  defp insert(sql, params), do: Ecto.Adapters.SQL.query!(Harness.Repo, sql, params)
  defp u(bin), do: Ecto.UUID.dump!(bin)

  setup do
    version_id = Ecto.UUID.generate()
    run_id = Ecto.UUID.generate()
    workspace_id = Ecto.UUID.generate()
    root = Harness.TestTmp.dir("siblings")
    File.mkdir_p!(root)

    on_exit(fn ->
      for {q, p} <- [
            {"DELETE FROM workspaces WHERE id = $1", [u(workspace_id)]},
            {"DELETE FROM runs WHERE id = $1", [u(run_id)]},
            {"DELETE FROM agent_versions WHERE id = $1", [u(version_id)]}
          ],
          do: Ecto.Adapters.SQL.query!(Harness.Repo, q, p)

      File.rm_rf!(root)
    end)

    insert(
      "INSERT INTO agent_versions (id, key, version, instructions, model_profile, limits, content_hash, status) VALUES ($1,$2,$3,$4,$5,$6,$7,$8)",
      [
        u(version_id),
        "coder-test",
        1,
        "you are a coding agent",
        "default",
        %{},
        "h",
        "published"
      ]
    )

    insert(
      "INSERT INTO runs (id, run_key, agent_key, agent_version_id, input, executing_principal, status, subject_type, subject_id) VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9)",
      [
        u(run_id),
        "run-#{run_id}",
        "coder-test",
        u(version_id),
        "siblings fixture",
        %{"type" => "person", "id" => "owner"},
        "completed",
        "Harness.Mission.Workspace",
        workspace_id
      ]
    )

    insert("INSERT INTO workspaces (id, path, status) VALUES ($1,$2,$3)", [
      u(workspace_id),
      root,
      "ready"
    ])

    {:ok, run_id: run_id, root: root}
  end

  defp dispatch(run_id, args, call_id) do
    input =
      %Harness.ToolCall{}
      |> Map.put(:arguments, args)
      |> Map.put(:context, %{
        ash_agent: %{run_id: run_id, invocation_key: "run:#{run_id}:12:#{call_id}"}
      })

    {:ok, json} = Actions.dispatch(input, [], %FakeContext{}, "apply_edit")
    Jason.decode!(json)
  end

  test "two sibling calls of one turn both land; the second says whom it followed", %{
    run_id: run_id,
    root: root
  } do
    text = "alpha = 1\nbeta = 1\n"
    File.write!(Path.join(root, "n.txt"), text)
    digest = Kit.digest(text)

    args = fn old, new ->
      %{"path" => "n.txt", "digest" => digest, "old_text" => old, "new_text" => new}
    end

    results =
      [{"alpha = 1", "alpha = 2", "call-a"}, {"beta = 1", "beta = 2", "call-b"}]
      |> Task.async_stream(fn {old, new, id} -> dispatch(run_id, args.(old, new), id) end,
        max_concurrency: 2,
        ordered: false,
        timeout: 30_000
      )
      |> Enum.map(fn {:ok, r} -> r end)

    assert [%{"ok" => true}, %{"ok" => true}] = results
    assert File.read!(Path.join(root, "n.txt")) == "alpha = 2\nbeta = 2\n"

    assert [%{"result" => %{"rebased_over" => [first], "mechanism" => "text"}}] =
             Enum.filter(results, &get_in(&1, ["result", "rebased_over"]))

    assert first in ["call-a", "call-b"]
  end
end
