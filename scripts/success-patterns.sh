#!/usr/bin/env bash
# success-patterns.sh — the S4 proposal/expiry replay over the recorded
# bench corpora, READ-ONLY: no model call, no fire; it writes
# nothing but its own stdout (and, with `mine --json`, a template file).
#
#   scripts/success-patterns.sh mine [--json <path>] [lib-dir]
#     The bench corpora's completed, RESOLVED runs — the runs table's
#     apply_edit-era bench runs (agent keys coder-bench-*), resolution
#     recomputed from the sealed output against the tickets' expect
#     strings, the same definition run_bench.exs applies — ->
#     Harness.Induction.SuccessPatterns.mine/2. Prints the corpus
#     composition, the template set (goal-shape key, check profile,
#     mechanism distribution, envelope quartiles, provenance), the
#     mechanism sanity aggregate (the live bands: text 74-82%, symbol ~7% —
#     a mis-clustering miner shows here), and the template set as the
#     config literal `:success_patterns_set` wants.
#
#   scripts/success-patterns.sh tsv-evidence <fire.tsv> <draw-id> [templates.json] [lib-dir]
#     Project a fire's per-ticket TSV rows into the evidence JSONL on
#     stdout: the `harness` arm is the baseline, the `harness-patterns` arm
#     is seeded with the template its ticket's declared check kind matches
#     (templates: config `:success_patterns_set`, or the --json file from
#     mine). Feed it to expire.
#
#   scripts/success-patterns.sh expire <evidence.jsonl> [templates.json] [lib-dir]
#     The expiry check over recorded draws: a template whose recorded A/B
#     was a small draw that a later, larger draw refutes (seeded runs
#     materially slower or worse) -> expire/2. Pure check for the replay —
#     not a background process.
#
# Runs inside the app container, on a host that has the journal database, e.g.
#
#   bin/devc.sh exec bash scripts/success-patterns.sh mine
#
# LIB defaults to /workspace/harness (a checkout containing this change).
set -euo pipefail

CMD="${1:-mine}"

case "$CMD" in
  mine)
    shift
    JSON=""
    if [ "${1:-}" = "--json" ]; then JSON="${2:?usage: success-patterns.sh mine [--json <path>] [lib-dir]}"; shift 2; fi
    LIB="${1:-/workspace/harness}"
    EXTRA_ARGS=("$JSON")
    ;;
  tsv-evidence)
    TSV="${2:?usage: success-patterns.sh tsv-evidence <fire.tsv> <draw-id> [templates.json] [lib-dir]}"
    DRAW="${3:?usage: success-patterns.sh tsv-evidence <fire.tsv> <draw-id> [templates.json] [lib-dir]}"
    # absolute TSV path only: the elixir below runs mix from the lib dir, so a relative TSV
    # path would resolve there and die in File.Error; refuse it with a clear line instead.
    case "$TSV" in
      /*) ;;
      *) echo "REFUSE: TSV path must be absolute (the script runs mix from the lib dir): $TSV" >&2; exit 2 ;;
    esac
    [ -f "$TSV" ] || { echo "no TSV file $TSV" >&2; exit 2; }
    # model mixing: only the arm-filtered rows project (arm column `harness` or
    # `harness-patterns`); they must all carry ONE distinct model (the bench TSV's `model`
    # column): never concatenate two models' rows before projecting.
    mixed=$(awk -F '\t' '
      ($2 == "harness" || $2 == "harness-patterns") && $3 != "" { m[$3] = 1 }
      END { n = 0; s = ""; for (k in m) { n++; s = (s == "" ? k : s ", " k) } if (n > 1) print s }
    ' "$TSV")
    if [ -n "$mixed" ]; then
      echo "REFUSE: mixed models ($mixed) — project one model's TSV at a time" >&2
      exit 2
    fi
    LIB="${5:-/workspace/harness}"
    EXTRA_ARGS=("$TSV" "$DRAW" "${4:-}")
    ;;
  expire)
    EVIDENCE="${2:?usage: success-patterns.sh expire <evidence.jsonl> [templates.json] [lib-dir]}"
    [ -f "$EVIDENCE" ] || { echo "no evidence file $EVIDENCE" >&2; exit 2; }
    LIB="${4:-/workspace/harness}"
    EXTRA_ARGS=("$EVIDENCE" "${3:-}")
    ;;
  *)
    echo "usage: success-patterns.sh mine [--json <path>] [lib-dir] | tsv-evidence <fire.tsv> <draw-id> [templates.json] [lib-dir] | expire <evidence.jsonl> [templates.json] [lib-dir]" >&2
    exit 2
    ;;
esac

cd "$LIB"
[ -d "$PWD/deps/ash_induction" ] || timeout 600 mix deps.get > /tmp/success-patterns-depsget.log 2>&1

cat > /tmp/success-patterns.exs <<'EXS'

[cmd | rest] = System.argv()

{:ok, _} = Application.ensure_all_started(:postgrex)
{:ok, _} = Application.ensure_all_started(:ecto_sql)
case Harness.Repo.start_link() do
  {:ok, _} -> :ok
  {:error, {:already_started, _}} -> :ok
end

alias Harness.Induction.SuccessPatterns
alias Harness.Mission.Catalogue

defmodule SP do
  # The template set: the --json file from `mine`, else the recorded
  # config set. Templates normalize to atom keys either way.
  def templates(path_or_nil) do
    ts =
      case path_or_nil do
        path when is_binary(path) and path != "" ->
          path |> File.read!() |> Jason.decode!() |> Map.fetch!("templates") |> Enum.map(&normalize/1)

        _ ->
          case Application.get_env(:harness, :success_patterns_set) do
            %{templates: ts} when is_list(ts) -> Enum.map(ts, &normalize/1)
            _ -> []
          end
      end

    if ts == [] do
      IO.puts("!! no template set: pass the mine --json file (or record :success_patterns_set)")
    end

    ts
  end

  def normalize(t) when is_map(t) do
    %{
      key: get(t, :key),
      # check stays a STRING: mine/2 emits `check` as a string and match/2
      # compares it with to_string(kind).
      check: get(t, :check),
      files: get(t, :files),
      mechanisms: stringify(get(t, :mechanisms)),
      mechanism_calls: get(t, :mechanism_calls),
      envelope: stringify(get(t, :envelope)),
      runs: get(t, :runs),
      provenance: get(t, :provenance) || [],
      version: get(t, :version) || 1
    }
  end

  def get(t, key) when is_atom(key), do: Map.get(t, key) || Map.get(t, Atom.to_string(key))
  def stringify(m) when is_map(m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)
  def to_int(nil), do: nil
  def to_int(s) when is_binary(s), do: String.to_integer(s)
  def decode(nil), do: %{}
  def decode(text) when is_binary(text), do: Jason.decode!(text)
  def decode(m) when is_map(m), do: m
end

tickets_dir = Path.join([File.cwd!(), "missions", "m1-ash-bench", "tickets"])

tickets =
  if File.dir?(tickets_dir) do
    Path.wildcard(Path.join(tickets_dir, "*.md"))
    |> Map.new(fn path ->
      id = path |> Path.basename() |> String.replace_suffix(".md", "")
      parsed = Catalogue.parse_ticket(File.read!(path))
      {id, %{kind: if(parsed.check == "suite", do: :suite, else: :script), expects: parsed.expect}}
    end)
  else
    %{}
  end

case cmd do
  "mine" ->
    [json_path] = rest

    # The corpora's completed bench runs (apply_edit era: agent keys
    # coder-bench-*). Resolution recomputes run_bench.exs' definition:
    # the sealed output contains every expect string.
    runs =
      Ecto.Adapters.SQL.query!(Harness.Repo, """
        select r.id::text, r.run_key, r.agent_key, r.output->>'value' as output,
               coalesce(r.tool_call_count, 0), coalesce(r.budget_spent, 0)
        from runs r
        where r.run_key like 'bench-%' and r.agent_key like 'coder-bench%'
          and r.status = 'completed'
        order by r.run_key
      """, []).rows

    # Wall per run from the model-call journal: first start -> last
    # completion (the caller names the run). This is the in-run span, a
    # shade under the bench TSV's wall_ms (which adds the watch tail); the
    # quartiles are relative either way.
    walls =
      Ecto.Adapters.SQL.query!(Harness.Repo, """
        select m.caller, min(m.started_at), max(m.completed_at)
        from model_calls m
        where m.caller like 'run:%'
        group by m.caller
      """, []).rows
      |> Map.new(fn [caller, start, stop] ->
        case String.split(caller, ":") do
          ["run", id, _seq] -> {id, {start, stop}}
          _ -> {caller, {start, stop}}
        end
      end)

    ids = Enum.map(runs, &hd/1)

    tool_rows =
      if ids == [] do
        []
      else
        Ecto.Adapters.SQL.query!(Harness.Repo, """
          select t.run_id::text, t.tool, t.args, t.result
          from tool_calls t
          where t.run_id::text = any($1::text[])
          order by t.run_id, t.seq
        """, [ids]).rows
      end

    tools_by_run =
      tool_rows
      |> Enum.group_by(&hd(&1), fn [_id, tool, args, result] ->
        %{
          "tool" => tool,
          "args" => SP.decode(args),
          "result" => SP.decode(result)
        }
      end)

    {corpus, {no_ticket, pre_ae}} =
      Enum.map_reduce(runs, {0, 0}, fn [id, run_key, agent_key, output, calls, tokens],
                                       {no_ticket, pre_ae} ->
        ticket = Regex.replace(~r/\Abench-(.+)-\d+\z/, run_key, "\\1")
        info = Map.get(tickets, ticket)
        tools = Map.get(tools_by_run, id, [])

        cond do
          info == nil ->
            {:skip_ticket, {no_ticket + 1, pre_ae}}

          not Enum.any?(tools, &(&1["tool"] == "apply_edit")) ->
            # not the apply_edit corpora (the earlier four-tool zoo)
            {:skip_apply_edit, {no_ticket, pre_ae + 1}}

          true ->
          resolved =
            is_binary(output) and
              (info.expects == [] or Enum.all?(info.expects, &String.contains?(output, &1)))

          wall =
            case Map.get(walls, id) do
              {start, stop} when start != nil and stop != nil ->
                start = DateTime.from_naive!(start, "Etc/UTC")
                stop = DateTime.from_naive!(stop, "Etc/UTC")
                DateTime.diff(stop, start, :millisecond)

              _ ->
                nil
            end

          facts = SuccessPatterns.Facts.of(tools)

          {%{
             run_key: run_key,
             agent_key: agent_key,
             ticket: ticket,
             check_kind: info.kind,
             resolved: resolved,
             wall_ms: wall,
             calls: calls,
             tokens: tokens,
             mechanisms: facts.mechanisms,
             files: facts.files
           }, {no_ticket, pre_ae}}
        end
      end)

    corpus = Enum.filter(corpus, &is_map/1)
    resolved_runs = Enum.filter(corpus, & &1.resolved)

    IO.puts("== corpus: #{length(corpus)} completed apply_edit-era bench run(s), " <>
             "#{length(resolved_runs)} resolved " <>
             "(skipped: #{no_ticket} without a ticket file, " <>
             "#{pre_ae} from the pre-apply_edit era)")

    corpus
    |> Enum.group_by(& &1.agent_key)
    |> Enum.sort()
    |> Enum.each(fn {agent, rs} ->
      IO.puts("   #{agent}: #{Enum.count(rs, & &1.resolved)}/#{length(rs)} resolved")
    end)

    templates = SuccessPatterns.mine(corpus, 1)

    IO.puts("== templates (#{length(templates)} goal-shape cluster(s)), version 1:")

    Enum.each(templates, fn t ->
      IO.puts(
        "  #{t.key} — #{t.runs} run(s), #{t.mechanism_calls} decided edit route(s)\n" <>
          "    mechanisms: #{inspect(t.mechanisms, limit: :infinity, charlists: :as_lists)}\n" <>
          "    envelope:   wall_ms #{inspect(t.envelope["wall_ms"], charlists: :as_lists)}  calls #{inspect(t.envelope["calls"], charlists: :as_lists)}  tokens #{inspect(t.envelope["tokens"], charlists: :as_lists)}\n" <>
          "    provenance: #{Enum.join(t.provenance, ", ")}"
      )
    end)

    agg = SuccessPatterns.aggregate_mechanisms(templates)

    IO.puts("== mechanism sanity (live bands: text 74-82%, symbol ~7%): #{inspect(agg, limit: :infinity, charlists: :as_lists)}")

    if json_path != "" do
      File.write!(json_path, Jason.encode!(%{"templates" => templates}))
      IO.puts("== templates written to #{json_path}")
    end

    IO.puts("== config literal for the bench branch (:success_patterns_set):")

    IO.puts(
      inspect(%{version: 1, templates: templates},
        pretty: true,
        limit: :infinity,
        printable_limit: :infinity,
        charlists: :as_lists,
        width: 100
      )
    )

  "tsv-evidence" ->
    [tsv, draw, json_path] = rest
    templates = SP.templates(json_path)

    by_kind = %{
      script: SuccessPatterns.match(templates, :script),
      suite: SuccessPatterns.match(templates, :suite)
    }

    if System.get_env("SP_DEBUG") do
      IO.puts("DEBUG templates=#{length(templates)} by_kind=#{inspect(by_kind, limit: :infinity, charlists: :as_lists)}")
      IO.puts("DEBUG tickets_kind_f5=#{inspect(get_in(tickets, ["f5-note-pin", :kind]))}")
    end

    tsv
    |> File.stream!()
    |> Enum.flat_map(fn line ->
      cols = String.split(String.trim_trailing(line, "\n"), "\t")

      case Enum.at(cols, 5) do
        nil ->
          []

        ticket when ticket in ["ticket", "", nil] ->
          []

        ticket ->
          case Enum.at(cols, 1) || "" do
            "harness" ->
              [
                %{
                  "draw" => draw,
                  "ticket" => ticket,
                  "role" => "baseline",
                  "resolved" => Enum.at(cols, 7) == "true",
                  "wall_ms" => SP.to_int(Enum.at(cols, 8)),
                  "template" => nil
                }
              ]

            "harness-patterns" ->
              kind = get_in(tickets, [ticket, :kind]) || :script
              t = Map.get(by_kind, kind)

              [
                %{
                  "draw" => draw,
                  "ticket" => ticket,
                  "role" => "seeded",
                  "resolved" => Enum.at(cols, 7) == "true",
                  "wall_ms" => SP.to_int(Enum.at(cols, 8)),
                  "template" => t && t.key
                }
              ]

            _ ->
              []
          end
      end
    end)
    |> Enum.each(&IO.puts(Jason.encode!(&1)))

  "expire" ->
    [evidence_path, json_path] = rest
    templates = SP.templates(json_path)

    rows =
      evidence_path
      |> File.stream!()
      |> Enum.map(&Jason.decode!/1)
      |> Enum.map(fn r ->
        %{
          draw: r["draw"],
          ticket: r["ticket"],
          role: String.to_existing_atom(r["role"]),
          resolved: r["resolved"] == true,
          wall_ms: r["wall_ms"],
          template: r["template"]
        }
      end)

    IO.puts("== evidence: #{length(rows)} row(s) from #{evidence_path}")

    accepted =
      rows
      |> Enum.map(& &1.template)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Enum.sort()

    IO.puts("== seeded template keys in the evidence: #{Enum.join(accepted, ", ") || "(none)"}")

    result = SuccessPatterns.expire(rows, templates)

    if result.expired == [] do
      IO.puts("== expired: (none) — the acceptance stands")
    else
      IO.puts("== expired:")

      Enum.each(result.expired, fn %{key: key, reason: reason} ->
        IO.puts("  #{key}: #{reason}")
      end)
    end

    IO.puts("== retained: #{Enum.join(result.retained, ", ") || "(none)"}")

    Enum.each(result.draws, fn d ->
      speed =
        if is_integer(d.seeded_wall) and is_integer(d.baseline_wall),
          do: " seeded_wall=#{d.seeded_wall} baseline_wall=#{d.baseline_wall} speed_fail?=#{d.speed_fail?}",
          else: ""

      IO.puts(
        "  draw #{d.draw}: n=#{d.tickets} regressions=#{d.regressions} wins=#{d.wins}#{speed} fails?=#{d.fails?}"
      )
    end)

  other ->
    raise "unknown command #{inspect(other)}"
end
EXS

mix run --no-start /tmp/success-patterns.exs "$CMD" "${EXTRA_ARGS[@]}"
