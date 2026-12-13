# P6.0 baseline bench: run a mission's locator tickets through the
# harness run path and record the central-question metrics.
#
#   export HARNESS_MISSION_KEY=<mission key with a ready workspace>
#   export HARNESS_BENCH_TICKETS=<tickets dir>   (default: missions/<key>/tickets)
#   export HARNESS_MODEL=<model label>           (default: local)
#   export HARNESS_BENCH_RESULTS=<dir>           (default: <root>/bench_results)
#   export HARNESS_BENCH_LIMIT=<n>               (optional: first n tickets)
#   export HARNESS_BENCH_MISSION=1               (each run starts under an approved
#                                                 mission from the ticket's catalogue item,
#                                                 judge off; see Harness.Bench.MissionArm)
#   export HARNESS_CATALOGUE_ROOT=<missions dir> (mission mode: where the catalogue and its
#                                                 check scripts are read from; the driver
#                                                 points it at the pristine checkout)
#   mix run priv/bench/run_bench.exs
#
# Per ticket: a fresh Run under run_key bench-<ticket>, watched to
# completion; `resolved` = the sealed output contains every `expect`
# string (the evaluator runs outside the agent's tool surface). Records
# one TSV row per ticket: date  model  mission  ticket  status  resolved
# step_count  tokens  wall_ms.
#
# This is the baseline RECORDING mechanism (programme P6); the incumbent
# comparison runs the same tickets against omp + workbench (P6.3).

require Ash.Query

alias Harness.{Dev, Execution, Mission}

owner = Dev.Seeds.owner()
mission_key = System.get_env("HARNESS_MISSION_KEY", "m0-locator")
model = System.get_env("HARNESS_MODEL", "local")

# A stamp per invocation: bench runs are records — re-running the bench
# must run FRESH tickets, not replay the previous sealed runs under the
# same run_key (that would append duplicate, stale rows to the record).
bench_stamp = System.get_env("HARNESS_BENCH_STAMP") || to_string(System.system_time(:second))

# __DIR__ is harness/priv/bench, so the harness root is TWO dirnames up
# (missions/ lives under harness/, not the repo root).
harness_root = Path.dirname(Path.dirname(__DIR__))
results_dir = System.get_env("HARNESS_BENCH_RESULTS", Path.join(harness_root, "bench_results"))

tickets_dir =
  System.get_env("HARNESS_BENCH_TICKETS") ||
    Path.join([harness_root, "missions", mission_key, "tickets"])

# (Not `case` here: a top-level `var = case ... end` loses the binding
# under Elixir's .exs script-form case expansion; `if` is safe.)
limit_raw = System.get_env("HARNESS_BENCH_LIMIT")

limit =
  if limit_raw && limit_raw =~ ~r/^\d+$/, do: String.to_integer(limit_raw), else: nil

# Mission mode: runs start under a mission (the done-condition runs). The catalogue's
# check scripts are read from the pristine checkout, never from this worktree.
mission_mode? = System.get_env("HARNESS_BENCH_MISSION") == "1"

if mission_mode? do
  case System.get_env("HARNESS_CATALOGUE_ROOT") do
    nil -> :ok
    "" -> :ok
    root -> Application.put_env(:harness, :catalogue_root, root)
  end
end

# Recording is Application-env opt-in (SelfCheck.evidence_path/0 reads no
# ambient env): promote the driver's variable here so the bench VM records
# while every subprocess the missions spawn — test suites included —
# defaults to off.
case System.get_env("HARNESS_SELF_CHECK_EVIDENCE") do
  nil -> :ok
  "" -> :ok
  path -> Application.put_env(:harness, :self_check_evidence_path, path)
end

# Compaction's log-only observer (rollout stage two): promote the flag and
# append every would-trigger to a JSONL, so the stage-three decision cites
# measured rates instead of a guess. Off unless the driver asks for it.
case System.get_env("HARNESS_COMPACTION_OBSERVE") do
  v when v in [nil, "", "0"] ->
    :ok

  _enabled ->
    loop = Application.get_env(:harness, :loop, [])

    compaction =
      loop
      |> Keyword.get(:compaction, [])
      |> Keyword.put(:enabled, true)

    Application.put_env(:harness, :loop, Keyword.put(loop, :compaction, compaction))

    case System.get_env("HARNESS_COMPACTION_EVENTS") do
      path when path not in [nil, ""] ->
        :telemetry.attach(
          "bench-compaction-observer",
          [:harness, :loop, :compaction],
          fn _event, measurements, metadata, _config ->
            row = %{
              "stamp" => System.get_env("HARNESS_BENCH_STAMP", ""),
              "boundary" => metadata[:boundary],
              "span_messages" => metadata[:span_messages],
              "span_tokens" => measurements[:span_tokens],
              "watermark" => metadata[:watermark],
              "merge" => metadata[:merge?]
            }

            File.write!(path, Jason.encode!(row) <> "\n", [:append])
          end,
          nil
        )

        IO.puts("BENCH compaction observer on -> #{path}")

      _unset ->
        :ok
    end
end

# The writer must exist before any ticket runs. A bad reference here once
# raised inside every ticket's watched run, was caught by the driver's
# per-ticket rescue, and marked the whole arm crashed after each mission had
# already completed - the evidence silently lost. Refuse instead.
if Application.get_env(:harness, :self_check_evidence_path) not in [nil, ""] do
  Code.ensure_loaded?(Harness.Mission.SelfCheck)

  unless function_exported?(Harness.Mission.SelfCheck, :record_verdicts, 3) do
    raise "HARNESS_SELF_CHECK_EVIDENCE is set but " <>
            "Harness.Mission.SelfCheck.record_verdicts/3 is not available"
  end
end

# --- workspace + daemon ----------------------------------------------------

{:ok, missions} =
  Ash.read(Ash.Query.filter(Ash.Query.new(Mission.Mission), key: mission_key), actor: owner)

# (List.first, not `[m | _] = missions || raise`: an empty list is
# truthy, so the || raise would never fire and the pattern would raise a
# bare MatchError instead of the explanatory message.)
mission =
  List.first(missions) ||
    raise "no mission row for #{mission_key}; run the workspace setup first"

workspaces =
  Mission.Workspace
  |> Ash.Query.filter(mission_id: mission.id)
  |> Ash.Query.filter(status: "ready")
  |> Ash.read!(actor: owner)

workspace =
  List.first(workspaces) ||
    raise "no ready workspace for #{mission_key}; run the workspace setup first"

{:ok, port} = Harness.Daemons.Pool.ensure_running(workspace.path)
IO.puts("BENCH daemon on #{port} (#{workspace.path})")

# --- ticket parsing + run helpers -------------------------------------------
# A ticket file: a `prompt:` header, indented continuation lines, then an
# `expect:` list of quoted strings. Tiny on purpose — tickets are data.
#
# defmodule, not defp-at-top-level: defp is module-scoped and illegal in
# script form; the module also gives the recursive parser a stable
# reference to call itself by.

defmodule Bench do
  require Ash.Query

  alias Harness.{Dev, Execution, Mission}

  def parse_ticket(content) do
    lines = String.split(content, "\n")
    do_parse(lines, [], [], false, %{})
  end

  defp do_parse([], prompt, expects, _in_prompt, kv),
    do: %{
      prompt: Enum.join(prompt, "\n") |> String.trim(),
      expect: expects,
      setup: Map.get(kv, :setup),
      check: Map.get(kv, :check)
    }

  defp do_parse([line | rest], prompt, expects, in_prompt, kv) do
    trimmed = String.trim(line)

    cond do
      trimmed == "prompt:" ->
        do_parse(rest, [], expects, true, kv)

      trimmed == "expect:" ->
        do_parse(rest, prompt, expects, false, kv)

      # A/B bench (A2): optional single-line keys `setup: <path>` (a fixture
      # patch the DRIVER applies before the run) and `check: <path>` (a check
      # script the EVALUATOR runs after it). Neither reaches the agent.
      not in_prompt and String.starts_with?(trimmed, "setup:") ->
        do_parse(rest, prompt, expects, false, Map.put(kv, :setup, key_value(trimmed)))

      not in_prompt and String.starts_with?(trimmed, "check:") ->
        do_parse(rest, prompt, expects, false, Map.put(kv, :check, key_value(trimmed)))

      # Append (A0b 12-03: this REPLACED the prompt per line, so every
      # harness bench run since P6.0 got only the prompt's last line). Same
      # text as the A/B driver's ticket_prompt for the omp arms: trimmed
      # indented lines joined by newlines, ended by the first unindented line.
      in_prompt and String.match?(line, ~r/^\s+\S/) ->
        do_parse(rest, prompt ++ [String.trim(line)], expects, true, kv)

      in_prompt ->
        do_parse([line | rest], prompt, expects, false, kv)

      not in_prompt and (trimmed == "" or String.starts_with?(trimmed, "#")) ->
        do_parse(rest, prompt, expects, false, kv)

      not in_prompt and String.starts_with?(trimmed, "-") ->
        expect =
          String.trim(trimmed |> String.replace_leading("-", "") |> String.trim())
          |> String.trim("\"")

        do_parse(rest, prompt, [expect | expects], false, kv)

      true ->
        do_parse(rest, prompt, expects, in_prompt, kv)
    end
  end

  defp key_value(line) do
    line
    |> String.split(":", parts: 2)
    |> Enum.at(1)
    |> case do
      nil -> nil
      v -> String.trim(v)
    end
  end

  # --- run one ticket -------------------------------------------------------

  def run_ticket(
        run_key,
        prompt,
        expects,
        started_at,
        owner,
        mission_key,
        model,
        item_key \\ nil,
        check_kind \\ nil
      ) do
    # The dispatch resolves the worktree through the run's subject
    # (run -> Harness.Mission.Workspace -> path); without it every tool call
    # degrades to workspace_unavailable. The bench's acceptance brought the
    # mission's workspace up first (workspace_setup.exs, same key).
    workspace =
      case Ash.read(Ash.Query.filter(Ash.Query.new(Mission.Mission), key: mission_key),
             actor: owner
           ) do
        {:ok, [m]} ->
          case Ash.read(
                 Ash.Query.filter(Ash.Query.new(Mission.Workspace),
                   mission_id: m.id,
                   status: "ready"
                 ),
                 actor: owner
               ) do
            {:ok, [ws]} -> ws
            {:ok, []} -> nil
            {:error, err} -> raise "workspace read failed: #{inspect(err)}"
          end

        {:ok, []} ->
          nil

        {:error, err} ->
          raise "mission read failed: #{inspect(err)}"
      end

    # `is nil` does not work here: this Elixir build (1.20.5) parses
    # `a is b` as a call for variable operands, and the expansion loses
    # script-form bindings (the same quirk selfbuild_run.exs documents;
    # `== nil` is the safe form — identity and == agree for nil).
    if workspace == nil do
      raise "no ready workspace under mission #{mission_key}; run workspace_setup first"
    end

    # The bench hides its own files behind a parentless baseline commit
    # (scripts/bench-lib.sh). The done-condition diffs from the workspace's `base`,
    # which must therefore be that commit, not the branch the worktree was cut from.
    baseline = System.get_env("HARNESS_BENCH_BASELINE")

    if baseline != nil do
      {:ok, workspace_uuid} = Ecto.UUID.dump(workspace.id)

      %{num_rows: 1} =
        Harness.Repo.query!("UPDATE workspaces SET base = $1 WHERE id = $2", [
          baseline,
          workspace_uuid
        ])
    end

    {:ok, runs} =
      Ash.read(Ash.Query.filter(Ash.Query.new(Execution.Run), run_key: run_key), actor: owner)

    run =
      case runs do
        [existing | _] when existing.status in [:completed, :failed, :cancelled] ->
          existing

        [running | _] ->
          running

        [] ->
          agent = System.get_env("HARNESS_BENCH_AGENT", "coder")

          attrs =
            if item_key do
              # Mission mode: the run starts under the ticket's approved mission.
              {:ok, mission} =
                case Harness.Bench.MissionArm.prepare(item_key, workspace, agent) do
                  {:ok, _} = ok -> ok
                  {:error, reason} -> raise "mission arm: #{inspect(reason)}"
                end

              Harness.Bench.MissionArm.run_attrs(mission, run_key, prompt, workspace)
            else
              %{
                agent: agent,
                run_key: run_key,
                input: prompt,
                subject_type: "Harness.Mission.Workspace",
                subject_id: workspace.id
              }
            end

          {:ok, started} = Ash.create(Execution.Run, attrs, action: :start, actor: owner)

          started
      end

    # The success-pattern seed row: the matched template's prior (suggested
    # envelope + expected mechanism distribution) as one intent-surface row.
    # Proposal-only and best-effort: it writes nothing but the row (no prompt
    # text, no meter), and a seed failure never fails the run it seeds.
    if is_atom(check_kind) do
      Harness.Induction.SuccessPatterns.seed_run(run.id, check_kind)
    end

    # The mission arm has no person: a run the done-condition parked for review ends the ticket.
    final = Dev.Acceptance.watch(run, 10, terminal_blocked: if(item_key, do: [:review], else: []))

    # The driver is the evidence writer (the one writer; see
    # Harness.Mission.SelfCheck's moduledoc): the run's FINAL verdict, one row
    # per criterion, with the run's repair count as the cost dimension. The
    # path comes from the promoted HARNESS_SELF_CHECK_EVIDENCE; nothing
    # records when it is unset.
    case Map.get(final, :verdict) do
      %{} = verdict ->
        Harness.Mission.SelfCheck.record_verdicts(
          verdict,
          Harness.Mission.SelfCheck.evidence_path(),
          Map.get(final, :repair_count)
        )

      _other ->
        :ok
    end

    wall_ms = System.os_time(:millisecond) - started_at

    output =
      case final.output do
        %{value: v} when is_binary(v) -> v
        %{"value" => v} when is_binary(v) -> v
        _ -> ""
      end

    resolved =
      final.status == :completed and
        (expects == [] or Enum.all?(expects, &String.contains?(output, &1)))

    # A2 (A/B bench): the row carries the run's tool-call count. The vendor
    # Run.Budget fragment keeps tool_call_count; fall back to counting the
    # journaled :tool Step rows. Never raises into the bench loop.
    tool_calls =
      if is_integer(Map.get(final, :tool_call_count)) do
        final.tool_call_count
      else
        count_tool_steps(final.id, owner)
      end

    [
      DateTime.utc_now() |> DateTime.to_iso8601(),
      model,
      mission_key,
      # The bare ticket id: run_key is "bench-<ticket>-<stamp>" (the A/B driver
      # matches this column against the ticket id; replace_suffix of "bench-"
      # left the whole run key, so A0b's real row read as a crash).
      Regex.replace(~r/\Abench-(.+)-\d+\z/, run_key, "\\1"),
      to_string(final.status),
      to_string(resolved),
      to_string(final.step_count || 0),
      # The run's token spend: the vendor Run.Budget columns ("tokens its
      # settled calls used"). There is no :tokens field on the run -
      # `final.tokens` was a KeyError that killed the whole bench after
      # one fire recorded zero rows for its first ticket.
      to_string(final.budget_spent || 0),
      to_string(wall_ms),
      to_string(tool_calls),
      # `check` is the EVALUATOR's verdict (evaluate.exs + the A/B TSV); the
      # bench row only carries the placeholder.
      "pending"
    ] ++ if(item_key, do: Harness.Bench.MissionArm.row_extras(final), else: [])
  end

  defp count_tool_steps(run_id, owner) do
    # The vendor Step fragment's field is `role` (:user/:assistant/:tool),
    # not `kind`.
    Harness.Execution.Step
    |> Ash.Query.filter(run_id: run_id, role: :tool)
    |> Ash.read!(actor: owner)
    |> length()
  rescue
    _ -> 0
  end
end

# --- main -------------------------------------------------------------------

all_tickets = Path.wildcard(Path.join(tickets_dir, "*.md")) |> Enum.sort_by(&Path.basename/1)
ticket_files = if limit, do: Enum.take(all_tickets, limit), else: all_tickets

# A2 (A/B bench): HARNESS_BENCH_ONLY=<ticket id> pins one ticket (A0 smoke
# and single-ticket re-runs point the driver at exactly one file).
ticket_files =
  case System.get_env("HARNESS_BENCH_ONLY") do
    nil ->
      ticket_files

    only ->
      Enum.filter(ticket_files, fn path ->
        path |> Path.basename() |> String.replace(~r/\.md$/, "") == only
      end)
  end

if ticket_files == [] do
  raise "no ticket files in #{tickets_dir}"
end

IO.puts("BENCH #{length(ticket_files)} tickets, model=#{model}")

# Mission mode refuses before any run starts: the judge must be off and every
# ticket's criteria deterministic. The driver reads this line into the row.
if mission_mode? do
  item_keys =
    for path <- ticket_files,
        do:
          Harness.Bench.MissionArm.item_key(
            tickets_dir,
            path |> Path.basename() |> String.replace(~r/\.md$/, "")
          )

  case Harness.Bench.MissionArm.preflight(item_keys) do
    :ok ->
      IO.puts(
        "BENCH mission mode: #{length(item_keys)} items, judge off, catalogue #{Harness.Mission.Catalogue.root()}"
      )

    {:error, reason} ->
      IO.puts("BENCH REFUSE mission arm: #{reason}")
      System.halt(3)
  end
end

File.mkdir_p!(results_dir)
# `Calendar.Date.to_iso8601/1` lives in the `:calendar` OTP app, which the
# newer OTP builds (28.5.0.9-class) removed from the distribution — core
# Date fields are the portable form (identical zero-padded ISO output).
bench_date = Date.utc_today()

date_str =
  "#{bench_date.year}-#{String.pad_leading("#{bench_date.month}", 2, "0")}-#{String.pad_leading("#{bench_date.day}", 2, "0")}"

out_file = Path.join(results_dir, "#{date_str}-#{model}.tsv")

header =
  ~w(date model mission ticket status resolved step_count tokens wall_ms tool_calls check) ++
    if(mission_mode?, do: Harness.Bench.MissionArm.extras_header(), else: [])

# Per-ticket flush: the TSV is the record, so it must survive a crash.
# The header goes out first and each row is appended as its ticket
# finishes; a later failure cannot erase the ones before it (one fire:
# the write-at-the-end lost everything when ticket 1's row raised).
existing = if File.exists?(out_file), do: File.read!(out_file), else: ""
if existing == "", do: File.write!(out_file, Enum.join(header, "\t") <> "\n")

rows =
  for path <- ticket_files do
    ticket_id = path |> Path.basename() |> String.replace(~r/\.md$/, "")
    content = File.read!(path)
    parsed = Bench.parse_ticket(content)
    %{prompt: prompt, expect: expects} = parsed

    if String.trim(prompt) == "" do
      IO.puts("#{ticket_id}: SKIP (empty prompt)")
      nil
    else
      started = System.os_time(:millisecond)

      row =
        try do
          Bench.run_ticket(
            "bench-#{ticket_id}-#{bench_stamp}",
            prompt,
            expects,
            started,
            owner,
            mission_key,
            model,
            if(mission_mode?, do: Harness.Bench.MissionArm.item_key(tickets_dir, ticket_id)),
            # S4: the seed-time goal shape is what the ticket DECLARES —
            # `check: suite` is the suite kind, any check script is the
            # script kind (the catalogue's rule).
            if(parsed[:check] == "suite", do: :suite, else: :script)
          )
        rescue
          e ->
            IO.puts("bench: #{ticket_id} CRASHED: #{Exception.message(e)}")

            [
              DateTime.utc_now() |> DateTime.to_iso8601(),
              model,
              mission_key,
              "#{ticket_id}-crash-#{bench_stamp}",
              "crashed",
              "false",
              "0",
              "0",
              to_string(System.os_time(:millisecond) - started),
              "0",
              "pending"
            ] ++ if(mission_mode?, do: ["na", "na"], else: [])
        end

      File.write!(out_file, Enum.join(row, "\t") <> "\n", [:append])
      IO.puts("bench: #{ticket_id} -> #{Enum.at(row, 4)} resolved=#{Enum.at(row, 5)}")
      row
    end
  end
  |> Enum.reject(&is_nil/1)

resolved_count = Enum.count(rows, fn row -> Enum.at(row, 5) == "true" end)
IO.puts("")
IO.puts("BENCH RESULT #{resolved_count}/#{length(rows)} resolved -> #{out_file}")
IO.puts(Enum.map_join(rows, "\n", &Enum.join(&1, "\t")))
