# Fan-out one bench ticket across child missions (Direction v2, delegation option A:
# the first real-ticket run). Run through scripts/fanout-ticket.sh, which prepares one
# hidden, fixture-applied workspace per child and tears them down afterwards:
#
#   HARNESS_MODEL_KEY=deepseek-v41-flash HARNESS_CLOUD_APPROVED=openrouter \
#     scripts/fanout-ticket.sh h11-clause-dedupe
#
# Prints, per child, `FANOUT child=<key> run=<id> status=<status>` with each criterion's
# verdict, then `FANOUT_RESULT verdict=<folded> passing=x/y`. The done-condition is the
# judge — no evaluator, no judge cascade.

require Ash.Query
import Ecto.Query, only: [from: 2]

Application.put_env(
  :harness,
  :catalogue_root,
  Path.expand("missions", Path.dirname(Path.dirname(__DIR__)))
)

# `solo` as a second argument runs the ticket as ONE child with every criterion, the parent's
# whole envelope and no respawn: the single-agent baseline the fan-out gate compares against,
# through the same mission, workspace, done-condition and model as a fan-out child.
{ticket, mode} =
  case System.argv() do
    [ticket] -> {ticket, :fanout}
    [ticket, "solo"] -> {ticket, :solo}
  end

parent_key = "m1-ash-bench/" <> ticket
id_prefix = parent_key <> "/"

{:ok, parent} = Harness.Mission.Catalogue.item(parent_key)

# The two children partition whatever criteria the item actually carries, by role:
# the hidden check rides one child, the suite and scope the other. h11, for one,
# has no `expect:` lines and so no AC-answer at all.
pick = fn suffix ->
  parent.criteria |> Enum.map(& &1["id"]) |> Enum.filter(&String.ends_with?(&1, "/" <> suffix))
end

groups =
  case mode do
    :solo ->
      %{"solo" => Enum.map(parent.criteria, & &1["id"])}

    :fanout ->
      %{
        "answer-check" => pick.("AC-answer") ++ pick.("AC-check"),
        "suite-scope" => pick.("AC-suite") ++ pick.("AC-scope")
      }
      |> Map.reject(fn {_key, ids} -> ids == [] end)
  end

# Declared with the decomposition (#102): the child that carries the answer and the hidden
# check needs the whole fix and then proves it; the suite-and-scope child, measured, finished
# in half its even share. Parent meters divide 2:1.
weights =
  %{"answer-check" => 2, "suite-scope" => 1, "solo" => 1} |> Map.take(Map.keys(groups))

owner = Harness.Dev.Seeds.owner()
suffixes = %{"answer-check" => "a", "suite-scope" => "b", "solo" => "a"}

subjects =
  Map.new(groups, fn {key, _} ->
    suffix = Map.fetch!(suffixes, key)

    {:ok, ws_missions} =
      Ash.read(
        Ash.Query.filter(
          Ash.Query.new(Harness.Mission.Mission),
          key: "fanout-#{ticket}-#{suffix}"
        ),
        actor: owner
      )

    [ws_mission] = ws_missions

    {:ok, workspaces} =
      Ash.read(
        Ash.Query.filter(
          Ash.Query.new(Harness.Mission.Workspace),
          mission_id: ws_mission.id,
          status: "ready"
        ),
        actor: owner
      )

    # An earlier attempt's row for this mission key can still read `ready` after its
    # worktree is gone; the workspace the script just set up is the newest.
    workspace = Enum.max_by(workspaces, & &1.created_at, DateTime)

    # The scripts hid the history: the workspace is a standalone repository whose one commit
    # is the post-fixture tree, so its `main` base no longer exists and the AC-scope footprint
    # (`git diff <base>...HEAD`) could say nothing ("the run did not record its changes"). Its
    # base is that one commit.
    {baseline, 0} = System.cmd("git", ["-C", workspace.path, "rev-parse", "HEAD"])

    {1, _} =
      Harness.Repo.update_all(
        from(w in "workspaces", where: w.id == type(^workspace.id, :binary_id)),
        set: [base: String.trim(baseline)]
      )

    workspace = %{workspace | base: String.trim(baseline)}

    # One workspace per child (decision 2); the input is the ticket's prompt for both.
    {key,
     %{
       subject_type: "Harness.Mission.Workspace",
       subject_id: workspace.id,
       input: parent.prompt
     }}
  end)

# HARNESS_FANOUT_TOOL_CALLS sizes the parent's tool-call meter (tokens scale with it): the
# ticket's own 60 is one agent's budget on a one-part ticket, and a solo baseline at a larger
# envelope separates what the model can do from what the budget allows.
parent =
  case System.get_env("HARNESS_FANOUT_TOOL_CALLS") do
    nil ->
      parent

    calls ->
      calls = String.to_integer(calls)
      scale = calls / parent.max_tool_calls

      parent
      |> Map.put(:max_tool_calls, calls)
      |> Map.update!(:max_prompt_tokens, &round(&1 * scale))
  end

{:ok, children} =
  Harness.Mission.Delegation.fanout_item(parent, groups, subjects,
    agent: "coder",
    actor: owner,
    weights: weights
  )

IO.puts(
  "FANOUT started " <>
    Enum.map_join(children, " ", fn {key, child} -> "#{key}=#{child.run.id}" end)
)

# The ladder (decision 4): each child repairs inside itself, a child that settles without a
# passing verdict is respawned once on its own workspace, then the folded verdict stands.
# HARNESS_FANOUT_AWAIT_MS bounds each await round (default: the ticket's deadline + 5 min).
await_ms =
  case System.get_env("HARNESS_FANOUT_AWAIT_MS") do
    nil -> parent.deadline * 1000 + 300_000
    ms -> String.to_integer(ms)
  end

settle =
  if mode == :solo,
    do: &Harness.Mission.Delegation.settle_once/3,
    else: &Harness.Mission.Delegation.settle/3

{settled, respawned} =
  settle.(children, subjects,
    agent: "coder",
    actor: owner,
    reader: fn id ->
      case Harness.Repo.get(Harness.Execution.Run, id) do
        nil -> nil
        run -> run
      end
    end,
    poll_ms: 15_000,
    timeout_ms: await_ms
  )

IO.puts("FANOUT respawned=#{Enum.join(respawned, ",")}")

for {key, child} <- Enum.sort(settled) do
  run = child[:run]

  if is_map(run) do
    IO.puts(
      "FANOUT child=#{key} run=#{run.id} status=#{run.status} " <>
        "calls=#{run.tool_call_count} steps=#{run.step_count}"
    )

    verdict = Map.get(run, :verdict)
    entries = if is_map(verdict), do: verdict["criteria"] || [], else: []

    for entry <- entries do
      reasons = Enum.join(List.wrap(entry["reasons"]), "; ")

      IO.puts(
        "FANOUT child=#{key} #{entry["id"]} #{entry["verdict"]}" <>
          if(reasons == "", do: "", else: " (#{reasons})")
      )
    end
  else
    IO.puts("FANOUT child=#{key} run=nil (the run row vanished?)")
  end
end

result = Harness.Mission.Delegation.verdict(settled)

IO.puts(
  "FANOUT_RESULT verdict=#{result["verdict"]} " <>
    "passing=#{result["counts"]["passing"]}/#{result["counts"]["total"]}"
)

System.halt(if(AshAgent.Mission.Verdict.passing?(result["verdict"]), do: 0, else: 1))
