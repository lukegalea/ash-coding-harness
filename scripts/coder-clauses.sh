#!/usr/bin/env bash
# coder-clauses.sh — the S3 proposal/expiry replay over the recorded
# failure history and recorded A/B draws, READ-ONLY: no model
# call, no fire, nothing written to any instructions.
#
#   scripts/coder-clauses.sh propose [lib-dir]
#     The bench corpora's failure journals (runs that failed, with their
#     recorded error codes) -> Harness.Induction.CoderPrompts.induce/2.
#     Prints the induced clauses ranked by inducing-failure count, each
#     with its provenance (which failures induced it) and the clauses the
#     current instructions dedupe out.
#
#   scripts/coder-clauses.sh expire <evidence.jsonl> [lib-dir]
#     The expiry check over recorded draws: a clause whose recorded A/B was
#     a small draw that a later, larger draw fails (Evidence.read/1 ->
#     expire/2). Pure check for the ratio/replay — not a background
#     process.
#
#   scripts/coder-clauses.sh tsv-evidence <fire.tsv> <draw-id> <set-csv> [lib-dir]
#     Project a fire's per-ticket TSV rows into the evidence JSONL on
#     stdout: the `harness-clauses` arm carries the clause set (set-csv,
#     comma separated), every other arm is the baseline (clauses []). Feed
#     it to expire/2.
#
# Runs where the intent replay does: inside the app container on the gate
# host, e.g.
#
#   bin/devc.sh exec bash scripts/coder-clauses.sh propose
#
# LIB defaults to /workspace/harness (the main checkout once S3 merges; a
# gate worktree of the s3 branch until then).
set -euo pipefail

CMD="${1:-propose}"
case "$CMD" in
  propose)
    LIB="${2:-/workspace/harness}"
    EXTRA_ARGS=()
    ;;
  expire)
    EVIDENCE="${2:?usage: coder-clauses.sh expire <evidence.jsonl> [lib-dir]}"
    LIB="${3:-/workspace/harness}"
    [ -f "$EVIDENCE" ] || { echo "no evidence file $EVIDENCE" >&2; exit 2; }
    EXTRA_ARGS=("$EVIDENCE")
    ;;
  tsv-evidence)
    TSV="${2:?usage: coder-clauses.sh tsv-evidence <fire.tsv> <draw-id> <set-csv> [lib-dir]}"
    DRAW="${3:?usage: coder-clauses.sh tsv-evidence <fire.tsv> <draw-id> <set-csv> [lib-dir]}"
    SET="${4:?usage: coder-clauses.sh tsv-evidence <fire.tsv> <draw-id> <set-csv> [lib-dir]}"
    LIB="${5:-/workspace/harness}"
    [ -f "$TSV" ] || { echo "no TSV file $TSV" >&2; exit 2; }
    EXTRA_ARGS=("$TSV" "$DRAW" "$SET")
    ;;
  *)
    echo "usage: coder-clauses.sh propose [lib-dir] | expire <evidence.jsonl> [lib-dir] | tsv-evidence <fire.tsv> <draw-id> <set-csv> [lib-dir]" >&2
    exit 2
    ;;
esac

cd "$LIB"
[ -d "$PWD/deps/ash_induction" ] || timeout 600 mix deps.get > /tmp/coder-clauses-depsget.log 2>&1

cat > /tmp/coder-clauses.exs <<'EXS'

[cmd | rest] = System.argv()

{:ok, _} = Application.ensure_all_started(:postgrex)
{:ok, _} = Application.ensure_all_started(:ecto_sql)
case Harness.Repo.start_link() do
  {:ok, _} -> :ok
  {:error, {:already_started, _}} -> :ok
end

alias Harness.Induction.CoderPrompts

# The recorded failure history: every bench run that failed, with the
# error code the journal recorded (the bench's
# coder-bench-* agent keys).
result =
  Ecto.Adapters.SQL.query!(Harness.Repo, """
    select run_key, status, coalesce(failure_class::text, ''), coalesce(error_code, '')
    from runs
    where agent_key like 'coder-bench%'
      and run_key like 'bench-%'
      and status = 'failed'
    order by run_key
  """, [])

failures =
  Enum.map(result.rows, fn [key, status, failure_class, error_code] ->
    %{key: key, status: status, failure_class: failure_class, error_code: error_code}
  end)

IO.puts("== failure history: #{length(failures)} failed bench run(s)")

Enum.each(Enum.frequencies_by(failures, & &1.error_code) |> Enum.sort_by(fn {_, n} -> -n end), fn {code, n} ->
  IO.puts("  #{code || "(none)"}: #{n}")
end)

case cmd do
  "propose" ->
    # What the failure history proposes, and what the current instructions
    # already carry (deduped out) — proposal-only, nothing ships from here.
    instructions = Harness.Dev.Seeds.instructions() <> Harness.Loop.Economy.prompt()
    undeduped = CoderPrompts.induce(failures, "")
    entries = CoderPrompts.induce(failures, instructions)
    entry_ids = Enum.map(entries, & &1.id)
    deduped = Enum.reject(undeduped, &(&1.id in entry_ids))

    IO.puts("== induced clauses (ranked by inducing failures), version 1:")

    entries
    |> Enum.sort_by(&{-length(&1.induced_from), &1.id})
    |> Enum.each(fn entry ->
      IO.puts(
        "  #{entry.id} (#{length(entry.induced_from)} failure(s)) [induced_by: #{entry.induced_by |> Enum.join(", ")}]\n" <>
          "    text: #{entry.text}\n" <>
          "    from: #{entry.induced_from |> Enum.join(", ")}"
      )
    end)

    if deduped == [] do
      IO.puts("== deduped against the current instructions: (none)")
    else
      IO.puts("== deduped against the current instructions:")

      Enum.each(deduped, fn entry ->
        IO.puts("  #{entry.id}: #{entry.text}")
      end)
    end

  "expire" ->
    path = Enum.at(rest, 0) || raise "expire needs an evidence file"
    rows = CoderPrompts.Evidence.read(path)
    IO.puts("== evidence: #{length(rows)} row(s) from #{path}")

    # The accepted set: the evidence's non-empty clause set (the bench
    # arm's set — the block the draws judged).
    accepted =
      rows
      |> Enum.map(& &1.clauses)
      |> Enum.reject(&(&1 == []))
      |> Enum.frequencies()
      |> case do
        freq when freq == %{} -> []
        freq -> freq |> Enum.max_by(fn {_, n} -> n end) |> elem(0)
      end

    IO.puts("== accepted clause set: #{Enum.join(accepted, ", ") || "(none)"}")

    entries =
      for id <- accepted do
        Enum.find(CoderPrompts.clauses(), &(&1.id == id)) ||
          raise "evidence names unknown clause #{inspect(id)}"
      end

    result = CoderPrompts.expire(rows, entries)

    if result.expired == [] do
      IO.puts("== expired: (none) — the acceptance stands")
    else
      IO.puts("== expired:")

      Enum.each(result.expired, fn %{id: id, reason: reason} ->
        IO.puts("  #{id}: #{reason}")
      end)
    end

    IO.puts("== retained: #{Enum.join(result.retained, ", ") || "(none)"}")

    Enum.each(result.draws, fn d ->
      IO.puts(
        "  draw #{d.draw}: n=#{d.cases} regressions=#{d.regressions} wins=#{d.wins} fails?=#{d.fails?}"
      )
    end)

  "tsv-evidence" ->
    # Project a fire TSV (analyze_ab's header) into the evidence JSONL:
    # the clauses arm names its set, every other arm is the baseline.
    [tsv, draw, set_csv] = rest
    set = String.split(set_csv, ",", trim: true)

    tsv
    |> File.stream!()
    |> Enum.flat_map(fn line ->
      cols = String.split(String.trim_trailing(line, "\n"), "\t")

      case Enum.at(cols, 5) do
        nil -> []
        ticket when ticket in ["ticket", "", nil] -> []

        ticket ->
          arm = Enum.at(cols, 1) || ""
          resolved = Enum.at(cols, 7) == "true"
          clauses = if(arm == "harness-clauses", do: set, else: [])

          [%{
            "clauses" => clauses,
            "case" => ticket,
            "resolved" => resolved,
            "draw" => draw
          }]
      end
    end)
    |> Enum.each(fn row -> IO.puts(Jason.encode!(row)) end)

  other ->
    raise "unknown command #{inspect(other)}"
end
# end of elixir
EXS

mix run --no-start /tmp/coder-clauses.exs "$CMD" "${EXTRA_ARGS[@]}"
