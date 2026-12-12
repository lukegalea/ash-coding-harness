# Judge-prompt clause A/B report: read the recorded judged outcomes (the
# self-check variants' evidence, see scripts/clause-ab.sh) and read back
# what the induction kernel ranks, with each ranked variant's assurance
# claim. A report proposes; nothing adopts — a person decides.
#
#   HARNESS_SELF_CHECK_EVIDENCE=<combined.jsonl> mix run priv/bench/clause_ab_report.exs

require Logger

alias Harness.Induction.Split
alias Harness.Induction.JudgePrompts.Evidence

path = System.get_env("HARNESS_SELF_CHECK_EVIDENCE")

path ||
  raise "set HARNESS_SELF_CHECK_EVIDENCE to the recorded evidence file (see scripts/clause-ab.sh)"

if not File.exists?(path), do: raise("no evidence at #{path}")

table = Evidence.read(path)

# The raw rows keep the repair dynamics that last-wins hides: for each
# {clauses, case, stamp}, the first recorded outcome is the variant's
# un-repaired behaviour, and every extra row is a repair pass. The stamp
# (the bench run a row belongs to) keeps passes from mixing across runs;
# older files without stamps read as one run.
raw_rows =
  File.stream!(path)
  |> Enum.flat_map(fn line ->
    case Jason.decode(line) do
      {:ok, %{"clauses" => clauses, "case" => case, "outcome" => outcome} = row} ->
        [
          {Enum.map(clauses, &String.to_atom/1), case, String.to_atom(outcome),
           %{
             stamp: Map.get(row, "stamp", ""),
             stage: Map.get(row, "stage"),
             citation: Map.get(row, "citation"),
             repairs: Map.get(row, "repairs")
           }}
        ]

      _other ->
        []
    end
  end)

pass_stats =
  raw_rows
  |> Enum.group_by(fn {clauses, _case, _outcome, _meta} -> clauses end)
  |> Map.new(fn {clauses, rows} ->
    by_case = Enum.group_by(rows, fn {_c, case, _o, meta} -> {case, meta.stamp} end)

    {rows_total, repairs_total, first_met} =
      by_case
      |> Map.values()
      |> Enum.reduce({0, 0, 0}, fn outcomes, {rows, repairs, first_met} ->
        {first_row, meta} = {outcomes |> hd() |> elem(2), outcomes |> hd() |> elem(3)}

        # new files carry the run's repair count per row; older files fall
        # back to row multiplicity (rows beyond the first were repair passes)
        case_repairs =
          case meta.repairs do
            nil -> length(outcomes) - 1
            n when is_integer(n) -> n
            _other -> 0
          end

        {rows + length(outcomes), repairs + case_repairs,
         first_met + ((first_row == :met && 1) || 0)}
      end)

    {clauses,
     %{cases: map_size(by_case), rows: rows_total, repairs: repairs_total, first_met: first_met}}
  end)

citation_stats =
  raw_rows
  |> Enum.filter(fn {_c, _case, _o, meta} -> meta.stage == "judged" end)
  |> Enum.group_by(fn {clauses, _case, _o, _meta} -> clauses end)
  |> Map.new(fn {clauses, rows} ->
    errors = Enum.count(rows, fn {_c, _case, _o, meta} -> meta.citation == "error" end)
    {clauses, %{judged: length(rows), errors: errors}}
  end)

stamps =
  raw_rows |> MapSet.new(fn {_c, _case, _o, meta} -> meta.stamp end) |> MapSet.to_list()

case map_size(table) do
  0 -> raise "no readable outcomes in #{path}"
  n -> Logger.info("recorded outcomes: #{n}")
end

run =
  Stream.iterate(1, &(&1 + 1))
  |> Enum.find_value(fn n ->
    case Evidence.propose(path,
           seed: 7,
           split: [salt: "clause-ab-#{n}", minimum_held_out: 1]
         ) do
      {:ok, %{partition: %{optimise: optimise}} = run} when optimise != [] -> run
      _ -> nil
    end
  end)

run || raise("no salt draws a usable split for the recorded cases")

IO.puts("")

IO.puts(
  "cases: #{map_size(table)} outcomes over #{length(run.partition.optimise)} optimise, " <>
    "#{length(run.partition.calibration)} calibration, #{length(run.partition.test)} test, " <>
    "#{length(run.partition.audit)} audit (salt #{run.partition.manifest["salt"]}, " <>
    "draw: #{Split.method()})"
)

IO.puts("")

if length(run.partition.optimise) < 3 do
  IO.puts(
    "small sample (#{length(run.partition.optimise)} optimise cases): the empty program can outrank on complexity; treat the order as a plumbing proof, not a preference."
  )

  IO.puts("")
end

for {signal, evaluation, claim} <-
      Enum.zip([run.candidates, run.evaluations, run.claims]) do
  clauses = Enum.join(signal.candidate["clauses"], ",")

  IO.puts(
    "#{String.pad_trailing((clauses == "" && "(no clauses)") || clauses, 44)} " <>
      "optimise #{String.pad_trailing(evaluation.optimise["accuracy"] || "-", 6)} " <>
      "cal #{String.pad_trailing(evaluation.calibration["accuracy"] || "-", 6)} " <>
      "#{claim.level} share #{claim.unknown_share || "-"}"
  )
end

IO.puts("")

IO.puts(
  "posterior calibrated?: #{run.posterior.calibrated?} — the ranking is advisory until a person certifies " <>
    "and activates; the ranked variant above is a proposal, never a switch."
)

IO.puts("")

IO.puts(
  "Un-repaired behaviour (what accuracy hides: a case's first recorded outcome is the variant as sent, each extra row a repair pass):"
)

for {clauses, stats} <- Enum.sort(pass_stats) do
  label = Enum.join(clauses, ",")
  label = if label == "", do: "(no clauses)", else: label

  IO.puts(
    "  #{String.pad_trailing(label, 46)} cases #{String.pad_trailing(to_string(stats.cases), 3)} " <>
      "first-pass met #{String.pad_trailing(to_string(stats.first_met), 3)} " <>
      "repair rows #{stats.repairs}"
  )
end

IO.puts("")

stamps_label = Enum.join(Enum.sort(stamps), ", ")
stamps_label = if stamps_label == "", do: "(none recorded)", else: stamps_label

IO.puts("bench runs in this file (stamps): #{stamps_label}")

IO.puts("")

IO.puts(
  "Judge citations (rows the judged stage produced; an error is a verdict whose citations left the shortlist):"
)

if citation_stats == %{} do
  message =
    if Enum.any?(raw_rows, fn {_clauses, _case, _outcome, meta} -> meta.stage != nil end) do
      "  (no judged rows recorded — the judge was off in this fire)"
    else
      "  (no judged rows recorded — this file predates stage recording)"
    end

  IO.puts(message)
else
  for {clauses, stats} <- Enum.sort(citation_stats) do
    label = Enum.join(clauses, ",")
    label = if label == "", do: "(no clauses)", else: label

    rate =
      if stats.judged == 0,
        do: "-",
        else: :erlang.float_to_binary(100 * stats.errors / stats.judged, decimals: 1)

    IO.puts(
      "  #{String.pad_trailing(label, 46)} judged #{String.pad_trailing(to_string(stats.judged), 4)} " <>
        "citation errors #{String.pad_trailing(to_string(stats.errors), 3)} (#{rate}%)"
    )
  end
end
