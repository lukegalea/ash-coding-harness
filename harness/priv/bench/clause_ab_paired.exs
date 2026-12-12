# Paired readout for the interleaved clause A/B: for each ticket, the two
# variants' first recorded outcome, side by side. The stamp's arm prefix
# (`ab-a-…` / `ab-b-…`) identifies the variant; the first row per
# {case, stamp} is the run's un-repaired outcome, as in
# priv/bench/clause_ab_report.exs. A report, not a verdict.
#
#   HARNESS_SELF_CHECK_EVIDENCE=<combined.jsonl> mix run priv/bench/clause_ab_paired.exs
path =
  System.get_env("HARNESS_SELF_CHECK_EVIDENCE") ||
    raise "set HARNESS_SELF_CHECK_EVIDENCE to the combined evidence file"

rows =
  File.stream!(path)
  |> Enum.flat_map(fn line ->
    case Jason.decode(line) do
      {:ok, %{"case" => case_id, "outcome" => outcome, "stamp" => stamp}}
      when is_binary(case_id) and is_binary(stamp) ->
        [{case_id, String.to_atom(outcome), stamp}]

      _other ->
        []
    end
  end)

firsts =
  rows
  |> Enum.group_by(fn {case_id, _outcome, stamp} -> {case_id, stamp} end)
  |> Map.new(fn {key, group} -> {key, group |> hd() |> elem(1)} end)

by_ticket =
  firsts
  |> Enum.group_by(fn {{case_id, _stamp}, _outcome} -> case_id end)
  |> Map.new(fn {case_id, entries} ->
    arms =
      Map.new(entries, fn {{_case, stamp}, outcome} ->
        arm = if String.starts_with?(stamp, "ab-a-"), do: :a, else: :b
        {arm, outcome}
      end)

    {case_id, arms}
  end)

tickets = by_ticket |> Map.keys() |> Enum.sort()

readable = fn
  nil -> "-"
  outcome -> to_string(outcome)
end

for ticket <- tickets do
  arms = Map.fetch!(by_ticket, ticket)

  IO.puts(
    String.pad_trailing(ticket, 40) <>
      " a=" <> String.pad_trailing(readable.(arms[:a]), 10) <> " b=" <> readable.(arms[:b])
  )
end

counts =
  Enum.reduce(tickets, %{both_met: 0, a_only: 0, b_only: 0, neither: 0, incomplete: 0}, fn ticket,
                                                                                           acc ->
    arms = Map.fetch!(by_ticket, ticket)
    a = arms[:a]
    b = arms[:b]

    cond do
      a == nil or b == nil -> Map.update!(acc, :incomplete, &(&1 + 1))
      a == :met and b == :met -> Map.update!(acc, :both_met, &(&1 + 1))
      a == :met -> Map.update!(acc, :a_only, &(&1 + 1))
      b == :met -> Map.update!(acc, :b_only, &(&1 + 1))
      true -> Map.update!(acc, :neither, &(&1 + 1))
    end
  end)

IO.puts("")

IO.puts(
  "pairs: #{length(tickets)} | both met #{counts.both_met} | a only #{counts.a_only} | " <>
    "b only #{counts.b_only} | neither #{counts.neither} | incomplete #{counts.incomplete}"
)
