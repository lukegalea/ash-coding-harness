# The call-level instruments' replay: journal dumps in, tables out. READ-ONLY, no model
# call, no database (the dumps are `scripts/call-level.sh dump` files).
#
#   mix run --no-start priv/bench/call_level.exs [options] host-a=/abs/host-a.jsonl [host-b=/abs/host-b.jsonl]
#
#   --tsv FILE        a draw's acceptance/ab TSV (repeatable): attaches each cell's resolved flag and wall
#   --corpus A,B      only these corpus ids (default: all whose host was given); `list` prints them
#   --pairs           the paired comparisons (Corpora.pairs/0) and pooled ones, with intervals
#   --repeat A,B      the SAME arm drawn twice (corpus A restricted to B's tickets, against B): the call-level
#                     numbers beside the per-ticket ones the draw-to-draw noise was measured on
#   --noise           the false-alarm rate: arms of one interface compared pairwise (Corpora.noise_sets/0)
#   --refusals        the run_contract census over every `run` call in the dumps, and the alias replay
#   --samples N       N hand-check rows per instrument over the selected corpora pooled, to check against the raw journal
#   --iterations N    bootstrap resamples (default 5000)
#
# Without --pairs / --refusals / --samples it prints every selected arm's instruments.
alias Harness.Bench.{CallLevel, Pool}
alias Harness.Bench.CallLevel.{Corpora, Journal, Refusals, Report}

{opts, hosts, _} =
  OptionParser.parse(System.argv(),
    strict: [
      tsv: [:string, :keep],
      corpus: :string,
      pairs: :boolean,
      noise: :boolean,
      repeat: :string,
      refusals: :boolean,
      samples: :integer,
      iterations: :integer
    ]
  )

iterations = opts[:iterations] || 5000
tsvs = Keyword.get_values(opts, :tsv)
only = opts[:corpus] && String.split(opts[:corpus], ",", trim: true)

if only == ["list"] do
  for c <- Corpora.all(),
      do: IO.puts("#{c.id}\t#{c.host}\t#{c.agent_key}\t#{c.lo}..#{c.hi}\t#{c.model}")

  System.halt(0)
end

if hosts == [] do
  IO.puts(
    :stderr,
    "usage: call_level.exs [--tsv F]... [--corpus A,B] [--pairs] [--refusals] [--samples N] HOST=dump.jsonl..."
  )

  System.halt(2)
end

rows = if tsvs == [], do: [], else: Pool.read(tsvs)

journals =
  Map.new(hosts, fn spec ->
    [host, path] = String.split(spec, "=", parts: 2)
    {host, path |> List.wrap() |> Journal.read() |> Journal.attach_cells(rows)}
  end)

corpora =
  Enum.filter(
    Corpora.all(),
    &(Map.has_key?(journals, &1.host) and (only == nil or &1.id in only))
  )

runs_of = fn c -> Corpora.runs(c, journals[c.host]) end

cell_count = fn c ->
  Enum.count(
    rows,
    &(&1.rep == c.draw and &1.arm == c.arm and
        String.contains?(&1.check_detail || "", "run=bench-"))
  )
end

if opts[:refusals] do
  run_rows =
    for {_host, runs} <- journals,
        {_key, run} <- runs,
        call <- run.calls,
        call.tool == "run",
        do: call

  IO.puts(run_rows |> Refusals.census() |> Refusals.format())
  IO.puts("")

  IO.puts(
    "== per corpus (run calls, run_contract refusals, of which the aliases would now pass first try)"
  )

  for c <- Corpora.all(),
      Map.has_key?(journals, c.host),
      runs = runs_of.(c),
      run_calls = Enum.flat_map(runs, fn r -> Enum.filter(r.calls, &(&1.tool == "run")) end),
      run_calls != [] do
    census = Refusals.census(run_calls)

    IO.puts(
      "  #{String.pad_trailing(c.id, 16)} #{String.pad_leading(Integer.to_string(census.calls), 4)} calls  #{String.pad_leading(Integer.to_string(census.contract_refused), 3)} refused (#{Float.round(census.contract_refused / census.calls * 100, 1)}%)  #{String.pad_leading(Integer.to_string(census.now_ok), 3)} would pass now"
    )
  end

  System.halt(0)
end

if opts[:repeat] do
  [a_id, b_id] = String.split(opts[:repeat], ",")
  a = Corpora.get(a_id)
  b = Corpora.get(b_id)
  ticket = fn run -> Regex.run(~r/\Abench-(.+)-\d+\z/, run.run_key) |> Enum.at(1) end
  b_runs = runs_of.(b)
  tickets = MapSet.new(b_runs, ticket)
  a_runs = Enum.filter(runs_of.(a), &(ticket.(&1) in tickets))

  IO.puts(
    "== repeat: #{a_id} restricted to the #{MapSet.size(tickets)} tickets of #{b_id} (#{length(a_runs)} runs) against #{b_id} (#{length(b_runs)} runs)"
  )

  ra = CallLevel.arm(a_runs, iterations: iterations)
  rb = CallLevel.arm(b_runs, iterations: iterations)
  IO.puts(Report.arm(a, ra))
  IO.puts("")
  IO.puts(Report.arm(b, rb))
  IO.puts("")

  IO.puts(
    Report.compare(
      "same arm, two draws",
      a_id,
      b_id,
      CallLevel.compare(ra, rb, iterations: iterations)
    )
  )

  for {label, run_list} <- [{a_id, a_runs}, {b_id, b_runs}] do
    cells = Enum.filter(run_list, &(&1.resolved != nil))

    IO.puts(
      "   #{label}: resolved #{Enum.count(cells, & &1.resolved)} of #{length(cells)}; wall #{Enum.sum(Enum.map(cells, &(&1.wall_ms || 0))) |> div(1000)} s"
    )
  end

  System.halt(0)
end

if opts[:noise] do
  for {name, family, ids} <- Corpora.noise_sets() do
    arms =
      for id <- ids, c = Corpora.get(id), Map.has_key?(journals, c.host) do
        {id, CallLevel.arm(runs_of.(c), iterations: 500)}
      end

    rows =
      arms
      |> CallLevel.noise(iterations: 500)
      |> Enum.filter(
        &(String.starts_with?(&1.name, "#{family} ") or &1.name == "model-attempt stall share")
      )

    IO.puts(
      "== noise: #{name}: #{length(arms)} arms, #{div(length(arms) * (length(arms) - 1), 2)} pairs"
    )

    for r <- rows,
        do:
          IO.puts(
            "  #{String.pad_trailing(r.name, 40)} flagged #{r.flagged} of #{r.pairs} pairs (#{if r.pairs > 0, do: Float.round(r.flagged / r.pairs * 100, 1), else: "n/a"}%)"
          )

    IO.puts("")
  end

  System.halt(0)
end

if opts[:pairs] do
  pair_report = fn name, base_runs, test_runs, base_id, test_id ->
    base = CallLevel.arm(base_runs, iterations: iterations)
    test = CallLevel.arm(test_runs, iterations: iterations)

    IO.puts(
      Report.compare(
        name,
        base_id,
        test_id,
        CallLevel.compare(base, test, iterations: iterations)
      )
    )

    IO.puts("")
  end

  for {name, base_id, test_id} <- Corpora.pairs(),
      b = Corpora.get(base_id),
      t = Corpora.get(test_id),
      Map.has_key?(journals, b.host) and Map.has_key?(journals, t.host) do
    pair_report.(name, runs_of.(b), runs_of.(t), base_id, test_id)
  end

  for {name, base_ids, test_ids} <- Corpora.pooled() do
    pool = fn ids -> ids |> Enum.map(&Corpora.get/1) |> Enum.flat_map(runs_of) end

    pair_report.(
      name,
      pool.(base_ids),
      pool.(test_ids),
      Enum.join(base_ids, "+"),
      Enum.join(test_ids, "+")
    )
  end

  System.halt(0)
end

if opts[:samples] do
  runs = Enum.flat_map(corpora, runs_of)

  IO.puts(
    "== hand-check samples over #{length(corpora)} corpora (#{Enum.map_join(corpora, ", ", & &1.id)}), #{length(runs)} runs"
  )

  for kind <- [:errors, :retried, :successes, :left_shift, :stalls, :tokens] do
    IO.puts("-- #{kind}")
    for line <- CallLevel.samples(runs, kind, opts[:samples]), do: IO.puts("   " <> line)
  end

  System.halt(0)
end

for c <- corpora do
  runs = runs_of.(c)
  cells = cell_count.(c)

  if rows != [] and cells != length(runs),
    do:
      IO.puts(
        "!! #{c.id}: #{length(runs)} journaled runs in the window, #{cells} cells with a run key in the TSV"
      )

  IO.puts(Report.arm(c, CallLevel.arm(runs, iterations: iterations)))
  IO.puts("")
end
