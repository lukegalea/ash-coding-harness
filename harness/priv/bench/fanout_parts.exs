# Fan a composite ticket out across its parts (see scripts/fanout-parts.sh): each part ticket is
# a child mission with its own envelope, workspace and checks, run through the same ladder as
# `fanout_ticket.exs`; the children's diffs are then applied to the integration workspace, which
# carries the composite's fixture, and the composite's own checks run there.
#
# Prints, per child, `PARTS child=<part> run=<id> status=<status> calls=<n> steps=<n>` and its
# criteria's verdicts, `PARTS integrate ...` per applied diff, and
# `PARTS_RESULT children=<passing>/<total> integrated=<pass|fail> calls=<sum> detail=...`.

require Ash.Query
import Ecto.Query, only: [from: 2]

Application.put_env(
  :harness,
  :catalogue_root,
  Path.expand("missions", Path.dirname(Path.dirname(__DIR__)))
)

[parent_ticket | parts] = System.argv()
set = "m1-ash-bench/"
suffixes = ~w(a b c d)
owner = Harness.Dev.Seeds.owner()

workspace_for = fn suffix ->
  {:ok, [ws_mission]} =
    Ash.read(
      Ash.Query.filter(
        Ash.Query.new(Harness.Mission.Mission),
        key: "fanout-#{parent_ticket}-#{suffix}"
      ),
      actor: owner
    )

  {:ok, workspaces} =
    Ash.read(
      Ash.Query.filter(
        Ash.Query.new(Harness.Mission.Workspace),
        mission_id: ws_mission.id,
        status: "ready"
      ),
      actor: owner
    )

  # The newest ready row is the workspace the script just set up; its base is its one
  # hidden-history commit (the `main` base does not exist in a standalone repository).
  workspace = Enum.max_by(workspaces, & &1.created_at, DateTime)
  {baseline, 0} = System.cmd("git", ["-C", workspace.path, "rev-parse", "HEAD"])

  {1, _} =
    Harness.Repo.update_all(
      from(w in "workspaces", where: w.id == type(^workspace.id, :binary_id)),
      set: [base: String.trim(baseline)]
    )

  %{workspace | base: String.trim(baseline)}
end

children =
  parts
  |> Enum.with_index()
  |> Map.new(fn {part, index} ->
    {:ok, item} = Harness.Mission.Catalogue.item(set <> part)

    {:ok, mission} =
      Harness.Mission.Missions.define_and_approve(set <> part, agent: "coder", actor: owner)

    workspace = workspace_for.(Enum.at(suffixes, index))

    {:ok, run} =
      Harness.Mission.Missions.start(
        mission,
        %{
          subject_type: "Harness.Mission.Workspace",
          subject_id: workspace.id,
          input: item.prompt
        },
        agent: "coder",
        actor: owner
      )

    {part, %{mission: mission, run: run, workspace: workspace}}
  end)

IO.puts("PARTS started " <> Enum.map_join(children, " ", fn {k, c} -> "#{k}=#{c.run.id}" end))

await_ms =
  case System.get_env("HARNESS_FANOUT_AWAIT_MS") do
    nil -> 3_600_000
    ms -> String.to_integer(ms)
  end

subjects =
  Map.new(children, fn {part, c} ->
    {:ok, item} = Harness.Mission.Catalogue.item(set <> part)

    {part,
     %{subject_type: "Harness.Mission.Workspace", subject_id: c.workspace.id, input: item.prompt}}
  end)

{settled, respawned} =
  Harness.Mission.Delegation.settle(children, subjects,
    agent: "coder",
    actor: owner,
    reader: fn id -> Harness.Repo.get(Harness.Execution.Run, id) end,
    poll_ms: 15_000,
    timeout_ms: await_ms
  )

IO.puts("PARTS respawned=#{Enum.join(respawned, ",")}")

calls =
  for {part, child} <- Enum.sort(settled), reduce: 0 do
    acc ->
      run = child.run

      IO.puts(
        "PARTS child=#{part} run=#{run.id} status=#{run.status} calls=#{run.tool_call_count} steps=#{run.step_count}"
      )

      entries = if is_map(run.verdict), do: run.verdict["criteria"] || [], else: []

      for e <- entries,
          do: IO.puts("PARTS child=#{part} #{e["id"]} #{e["verdict"]}")

      acc + (run.tool_call_count || 0)
  end

verdict = Harness.Mission.Delegation.verdict(settled)
passing = verdict["counts"]["passing"]
total = verdict["counts"]["total"]

# Integrate: each child's change as one patch against its own baseline, applied to the
# integration workspace (the composite's fixture: every part's defect).
merge = workspace_for.("m")

for {part, child} <- Enum.sort(settled) do
  path = child.workspace.path
  System.cmd("git", ["-C", path, "add", "-N", "."], stderr_to_stdout: true)
  {patch, 0} = System.cmd("git", ["-C", path, "diff", "--binary", child.workspace.base])
  patch_file = Path.join(System.tmp_dir!(), "parts-#{parent_ticket}-#{part}.patch")
  File.write!(patch_file, patch)

  {out, code} =
    System.cmd("git", ["-C", merge.path, "apply", patch_file], stderr_to_stdout: true)

  IO.puts(
    "PARTS integrate #{part} bytes=#{byte_size(patch)} apply_exit=#{code} #{String.slice(out, 0, 200)}"
  )
end

{:ok, parent} = Harness.Mission.Catalogue.item(set <> parent_ticket)
specs = Harness.Mission.Catalogue.checks_for(parent.checks, parent.criteria)
checks = Harness.Mission.Checks.run(merge.path, specs)
changes = Harness.Mission.Checks.changes(merge.path, merge.base) || []

scope = ["harness/lib/", "harness/test/", "harness/priv/", "harness/config/"]
outside = for %{"path" => p} <- changes, not Enum.any?(scope, &String.starts_with?(p, &1)), do: p

detail =
  checks
  |> Enum.map(fn c ->
    "#{c["id"]}:exit=#{c["exit"]}#{if c["counts"], do: inspect(c["counts"]), else: ""}"
  end)
  |> Enum.join(" ")

checks_ok? =
  checks != [] and
    Enum.all?(checks, fn c ->
      c["exit"] == 0 and (is_nil(c["counts"]) or c["counts"]["failures"] in [nil, 0])
    end)

integrated? = checks_ok? and outside == []

IO.puts(
  "PARTS_RESULT children=#{passing}/#{total} integrated=#{if integrated?, do: "pass", else: "fail"} " <>
    "calls=#{calls} outside_scope=#{length(outside)} detail=#{detail}"
)

System.halt(if(integrated?, do: 0, else: 1))
