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

Application.put_env(
  :harness,
  :catalogue_root,
  Path.expand("missions", Path.dirname(Path.dirname(__DIR__)))
)

[ticket] = System.argv()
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
  %{
    "answer-check" => pick.("AC-answer") ++ pick.("AC-check"),
    "suite-scope" => pick.("AC-suite") ++ pick.("AC-scope")
  }
  |> Map.reject(fn {_key, ids} -> ids == [] end)

owner = Harness.Dev.Seeds.owner()
suffixes = %{"answer-check" => "a", "suite-scope" => "b"}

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

    {:ok, [workspace]} =
      Ash.read(
        Ash.Query.filter(
          Ash.Query.new(Harness.Mission.Workspace),
          mission_id: ws_mission.id,
          status: "ready"
        ),
        actor: owner
      )

    # One workspace per child (decision 2); the input is the ticket's prompt for both.
    {key,
     %{
       subject_type: "Harness.Mission.Workspace",
       subject_id: workspace.id,
       input: parent.prompt
     }}
  end)

{:ok, children} =
  Harness.Mission.Delegation.fanout(parent_key, groups, subjects, agent: "coder", actor: owner)

IO.puts(
  "FANOUT started " <>
    Enum.map_join(children, " ", fn {key, child} -> "#{key}=#{child.run.id}" end)
)

settled =
  Harness.Mission.Delegation.await(children,
    reader: fn id ->
      case Harness.Repo.get(Harness.Execution.Run, id) do
        nil -> nil
        run -> run
      end
    end,
    poll_ms: 15_000,
    timeout_ms: parent.deadline * 1000 + 300_000
  )

for {key, child} <- Enum.sort(settled) do
  run = child[:run]

  if is_map(run) do
    IO.puts("FANOUT child=#{key} run=#{run.id} status=#{run.status}")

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
