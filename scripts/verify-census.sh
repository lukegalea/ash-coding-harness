#!/usr/bin/env bash
# verify-census.sh — the test-door evidence replay (;
# READ-ONLY: no model call, no fire; it writes nothing but its own stdout).
#
#   scripts/verify-census.sh [lib-dir]
#
# The question (the verify lane's evidence bar): is a scope router for the
# model's test calls worth building? i.e. a `scope: changed | failing | file |
# all` intent whose composer resolves `changed` from the run's edit footprint
# and `failing` from the last failing run. Threshold, stated before the rows:
# the router must plausibly COVER >= 30% of the test calls AND address a
# measurable cost (tokens, calls or wall, outside the +-10% band); else the
# census is the deliverable.
#
# Corpora: every post-12-10 draw's runs (run keys >= 1796944002, all arms:
# ds95 , ds100 + zoo, ds105 [voided, kept for behaviour],
# ds106, ds110, ds115, ds121), the same ~4.8k-call journal the
# intent/catalog censuses read. Test calls = the `test` tool, shell
# `mix test`, and `run` mix.test.
#
# Sections:
#   1 scope distribution (+ wall per scope) and the whole-suite-after-edit table
#   2 reruns without a relevant edit between them; reruns of the same failing test
#   3 cost: wall and result tokens per test result, the carry share of prompt
#     tokens, the result classes (pass / failures / no summary) and their noise
#   4 edit footprint -> conventional test mapping vs the model's chosen scope
#     (equal / exceeds / covers / miss / unmapped); the wall a SAFE `changed`
#     router (one that never skips an affected test, so escalates to the whole
#     suite on an unmapped footprint file) would add or save
#   5 structured-result value: failure reruns, output greps, what follows a failure
#   6 10 sampled test calls for hand verification
#
# Runs where the other replays do (inside the app container on the gate host):
#
#   bin/devc.sh exec bash scripts/verify-census.sh
#
# The existence oracle for the conventional mapping is LIB's test tree (main
# today, not each run's historical tree; a caveat printed with the table).
set -euo pipefail
LIB="${1:-/workspace/harness}"
cd "$LIB"
[ -d "$PWD/deps/ash_induction" ] || timeout 600 mix deps.get > /tmp/verify-census-depsget.log 2>&1

: "${PGDATABASE:=harness_dev}"
export PGDATABASE

cat > /tmp/verify-census.exs <<'EXS'
Logger.configure(level: :warning)
{:ok, _} = Application.ensure_all_started(:postgrex)
{:ok, _} = Application.ensure_all_started(:ecto_sql)

case Harness.Repo.start_link() do
  {:ok, _} -> :ok
  {:error, {:already_started, _}} -> :ok
end

defmodule VerifyCensus do
  @lo 1_796_944_002
  @edit_tools ~w(apply_edit edit write edit_symbol rewrite edit_section edit_json ash_edit)
  @mut_verbs ~w(mix.format mix.codegen mix.migrate fs.rm git.clean mix.eval)
  @mut_shell ~r/\bmix\s+(format|ash\.codegen|ecto\.|ash_postgres\.|deps\.get)|\brm\b|git\s+(clean|checkout|apply|stash|restore)|\bsed\s+-i|\bmv\b|\bcp\b|\btouch\b/

  @draws [
    {"ds95", 1_796_944_002, 1_796_946_088},
    {"ds100", 1_796_949_240, 1_796_953_579},
    {"ds105", 1_797_007_490, 1_797_010_709},
    {"ds106", 1_797_011_212, 1_797_014_676},
    {"ds110", 1_797_018_354, 1_797_021_183},
    {"ds115", 1_797_023_960, 1_797_027_314},
    {"ds121", 1_797_044_083, 1_797_047_767}
  ]

  def lo, do: @lo

  def draw_of(run_key) do
    t = run_key |> String.split("-") |> List.last() |> String.to_integer()

    Enum.find_value(@draws, "other", fn {n, a, b} -> t >= a and t <= b && n end)
  end

  def dec(nil), do: %{}

  def dec(t) when is_binary(t) do
    case Jason.decode(t) do
      {:ok, %{} = m} -> m
      _ -> %{}
    end
  end

  def rel("harness/" <> p), do: p
  def rel(p), do: p

  def ok?(c), do: c.r["ok"] == true

  # --- the footprint ------------------------------------------------------

  def edit_paths(c) do
    cond do
      c.tool not in @edit_tools or not ok?(c) ->
        []

      c.tool == "rewrite" ->
        if c.a["apply"], do: Enum.map(c.a["paths"] || [], &rel/1), else: []

      true ->
        path = c.a["path"] || (is_map(c.r["result"]) && c.r["result"]["path"]) || nil
        if is_binary(path), do: [rel(path)], else: []
    end
  end

  def test?(c) do
    cond do
      c.tool == "test" -> true
      c.tool == "shell" -> Regex.match?(~r/\bmix\s+test\b/, c.a["command"] || "")
      c.tool == "run" -> c.a["verb"] == "mix.test"
      true -> false
    end
  end

  def mutation?(c) do
    cond do
      c.tool == "shell" -> ok?(c) and Regex.match?(@mut_shell, c.a["command"] || "")
      c.tool == "run" -> ok?(c) and c.a["verb"] in @mut_verbs
      true -> false
    end
  end

  def events(calls) do
    Enum.flat_map(calls, fn c ->
      cond do
        test?(c) -> [{:test, c}]
        (p = edit_paths(c)) != [] -> [{:edit, c, p}]
        mutation?(c) -> [{:mut, c}]
        true -> []
      end
    end)
  end

  # --- the model's chosen scope --------------------------------------------

  def target(c) do
    case c.tool do
      "test" ->
        {String.trim(c.a["target"] || ""), c.a["tag"]}

      "run" ->
        p = c.a["params"] || %{}
        {String.trim(p["target"] || ""), p["tag"]}

      "shell" ->
        toks = OptionParser.split(c.a["command"] || "")
        idx = Enum.find_index(toks, &(&1 == "test")) || 0
        rest = Enum.drop(toks, idx + 1)
        {rest |> Enum.reject(&String.starts_with?(&1, "-")) |> Enum.join(" "), nil}
    end
  end

  def targets(t), do: t |> String.split(~r/[\s,]+/, trim: true) |> Enum.map(&rel/1)

  def scope_kind({tg, tag}) do
    ts = targets(tg)

    cond do
      ts == [] -> if tag in [nil, ""], do: :all, else: :tag_all
      tag not in [nil, ""] -> :tag_path
      length(ts) > 1 -> if Enum.all?(ts, &Regex.match?(~r/_test\.exs?(:\d+)?$/, &1)), do: :multi_file, else: :multi_other
      Regex.match?(~r/_test\.exs:\d+$/, hd(ts)) -> :file_line
      Regex.match?(~r/\.exs?$/, hd(ts)) -> :file
      true -> :dir
    end
  end

  def chosen_files(tgt) do
    case scope_kind(tgt) do
      k when k in [:all, :tag_all] -> :all
      _ -> tgt |> elem(0) |> targets() |> Enum.map(&String.replace(&1, ~r/:\d+$/, "")) |> MapSet.new()
    end
  end

  # --- conventional mapping (the pure part a router would own) ---------------

  # footprint file -> {:tests, set} | :all | :dbschema | :unmapped
  def conv(p, exist, created) do
    cond do
      String.starts_with?(p, "test/") and String.ends_with?(p, "_test.exs") ->
        {:tests, MapSet.new([p])}

      String.starts_with?(p, "test/") or p in ["mix.exs", "mix.lock"] or String.starts_with?(p, "config/") ->
        :all

      String.starts_with?(p, "lib/") and String.ends_with?(p, ".ex") ->
        cand = "test/" <> (p |> String.replace_prefix("lib/", "") |> String.replace_suffix(".ex", "_test.exs"))
        if MapSet.member?(exist, cand) or MapSet.member?(created, cand), do: {:tests, MapSet.new([cand])}, else: :unmapped

      String.starts_with?(p, "priv/") ->
        :dbschema

      true ->
        :unmapped
    end
  end

  def mapping(fp, exist, created) do
    Enum.reduce(fp, {MapSet.new(), MapSet.new()}, fn p, {t, f} ->
      case conv(p, exist, created) do
        {:tests, s} -> {MapSet.union(t, s), f}
        flag -> {t, MapSet.put(f, flag)}
      end
    end)
  end

  # --- the result ---------------------------------------------------------

  def tres(%{tool: "test"} = c) do
    r = c.r

    cond do
      r["ok"] != true -> :tool_error
      r["result"]["summary_found"] == true -> if r["result"]["failed"] == 0 and r["result"]["exit_status"] == 0, do: :pass, else: :fail
      true -> :no_summary
    end
  end

  def tres(_), do: nil

  # "Result: 0 tests, N invalid": a setup failure ExUnit counts as invalid, the
  # report reads as no summary (the tail's noise).
  def no_summary_kind(c) do
    tail = to_string(c.r["result"]["tail"]) <> to_string(c.r["result"]["compile_error"])

    cond do
      Regex.match?(~r/Result: 0 tests, \d+ invalid/, tail) and Regex.match?(~r/migrat/i, tail) -> :setup_not_migrated
      Regex.match?(~r/Result: 0 tests, \d+ invalid/, tail) -> :setup_invalid
      Regex.match?(~r/CompileError|error:|undefined function|Compilation error/, tail) -> :compile_error
      true -> :other
    end
  end

  def pct(a, b), do: if(b == 0, do: "0.0%", else: :erlang.float_to_binary(a / b * 100, decimals: 1) <> "%")
  def f1(x), do: :erlang.float_to_binary(x * 1.0, decimals: 1)

  def median([]), do: 0.0

  def median(l) do
    s = Enum.sort(l)
    n = length(s)
    if rem(n, 2) == 1, do: Enum.at(s, div(n, 2)) * 1.0, else: (Enum.at(s, div(n, 2) - 1) + Enum.at(s, div(n, 2))) / 2
  end
end

alias VerifyCensus, as: V

res =
  Ecto.Adapters.SQL.query!(
    Harness.Repo,
    """
    select r.run_key, r.id::text, extract(epoch from t.recorded_at)::bigint, t.tool,
           coalesce(t.args, '{}'), coalesce(t.result, '{}'), t.exit_code, coalesce(t.duration_ms, 0),
           r.prompt_tokens_used
    from runs r join tool_calls t on t.run_id = r.id
    where ((string_to_array(r.run_key,'-'))[array_length(string_to_array(r.run_key,'-'),1)])::bigint >= $1
    order by r.run_key, t.recorded_at, t.id
    """,
    [V.lo()],
    timeout: :infinity
  )

calls =
  Enum.map(res.rows, fn [run_key, run_id, rec, tool, args, result, exit, dur, ptok] ->
    %{run_key: run_key, run_id: run_id, rec: rec, tool: tool, a: V.dec(args), r: V.dec(result), raw: result, exit: exit, dur: dur, ptok: ptok}
  end)

# Within one recorded second the journal ties; a call ended at `rec` started at
# rec - dur, so sequential execution orders by (rec, start).
runs =
  calls
  |> Enum.group_by(& &1.run_key)
  |> Map.new(fn {k, v} -> {k, Enum.sort_by(v, &{&1.rec, &1.rec - &1.dur / 1000})} end)

prompt_tokens = calls |> Enum.uniq_by(& &1.run_key) |> Enum.map(& &1.ptok) |> Enum.sum()

exist = "test/**/*_test.exs" |> Path.wildcard() |> MapSet.new()
IO.puts("== corpora: #{map_size(runs)} runs, #{length(calls)} tool calls (run keys >= #{V.lo()}); test tree oracle: #{MapSet.size(exist)} files in #{File.cwd!()}")

test_calls = Enum.filter(calls, &V.test?/1)
by_tool = Enum.frequencies_by(test_calls, & &1.tool)
IO.puts("== test calls: #{length(test_calls)} (#{inspect(by_tool)}); per draw: " <>
  (test_calls |> Enum.frequencies_by(&V.draw_of(&1.run_key)) |> Enum.sort() |> Enum.map_join(", ", fn {d, n} -> "#{d} #{n}" end)))

# tool time only: run wall (model time included) is in the bench TSVs, the evidence doc compares against it
total_tool_wall = calls |> Enum.map(& &1.dur) |> Enum.sum()

test_wall = test_calls |> Enum.map(& &1.dur) |> Enum.sum()

# ---------------------------------------------------------------------------
IO.puts("\n== 1. scope distribution")
kinds = Enum.map(test_calls, &{V.scope_kind(V.target(&1)), &1})

for {k, n} <- kinds |> Enum.frequencies_by(&elem(&1, 0)) |> Enum.sort_by(&-elem(&1, 1)) do
  walls = for {^k, c} <- kinds, do: c.dur / 1000
  IO.puts("   #{String.pad_trailing(to_string(k), 11)} #{String.pad_leading(to_string(n), 4)} #{String.pad_leading(V.pct(n, length(test_calls)), 6)}   wall median #{V.f1(V.median(walls))}s  mean #{V.f1(Enum.sum(walls) / n)}s  max #{V.f1(Enum.max(walls))}s")
end

IO.puts("   whole-suite calls, by the number of distinct files edited so far in the run:")

whole =
  for {_k, v} <- runs, reduce: [] do
    acc ->
      {_, out} =
        Enum.reduce(V.events(v), {MapSet.new(), []}, fn
          {:edit, _c, p}, {fp, o} -> {MapSet.union(fp, MapSet.new(p)), o}
          {:test, c}, {fp, o} -> if V.scope_kind(V.target(c)) == :all, do: {fp, [{MapSet.size(fp), fp, c} | o]}, else: {fp, o}
          _, a -> a
        end)

      out ++ acc
  end

for {n, rows} <- whole |> Enum.group_by(&elem(&1, 0)) |> Enum.sort() do
  only_cfg = Enum.count(rows, fn {_, fp, _} -> Enum.all?(fp, &(String.starts_with?(&1, "config/") or &1 in ["mix.exs"])) end)
  IO.puts("     #{n} file(s): #{length(rows)} calls (#{only_cfg} with only config/mix.exs in the footprint: no conventional test exists to narrow to)")
end

# ---------------------------------------------------------------------------
IO.puts("\n== 2. reruns without a relevant edit between them")

pairs =
  for {k, v} <- runs, reduce: [] do
    acc ->
      {_, _, _, ps} =
        Enum.reduce(V.events(v), {nil, 0, 0, []}, fn
          {:test, c}, {nil, _, _, ps} -> {c, 0, 0, ps}
          {:test, c}, {prev, e, m, ps} -> {c, 0, 0, [%{run: k, prev: prev, cur: c, edits: e, muts: m} | ps]}
          {:edit, _, _}, {prev, e, m, ps} -> {prev, e + 1, m, ps}
          {:mut, _}, {prev, e, m, ps} -> {prev, e, m + 1, ps}
        end)

      ps ++ acc
  end

np = length(pairs)
noedit = Enum.filter(pairs, &(&1.edits == 0))
same = fn p -> V.target(p.prev) == V.target(p.cur) end
same_noedit = Enum.filter(noedit, same)
same_noedit_nomut = Enum.filter(same_noedit, &(&1.muts == 0))

IO.puts("   consecutive test-call pairs in a run: #{np}")
IO.puts("   no edit between: #{length(noedit)} (#{V.pct(length(noedit), np)}); of those the SAME target again: #{length(same_noedit)}; and no format/migrate/codegen/rm between either: #{length(same_noedit_nomut)} (#{V.pct(length(same_noedit_nomut), np)} of pairs)")

prev_class = fn p -> V.tres(p.prev) end
failing_same = Enum.filter(same_noedit_nomut, &(prev_class.(&1) in [:fail, :no_summary]))
IO.puts("   reruns of the same FAILING (or no-summary) target with nothing between: #{length(failing_same)}")
IO.puts("   no-edit pairs with a DIFFERENT target (probing another file, no rerun): #{length(noedit) - length(same_noedit)}")

# ---------------------------------------------------------------------------
IO.puts("\n== 3. cost")
IO.puts("   test tool wall: #{V.f1(test_wall / 60000)} min of #{V.f1(total_tool_wall / 60000)} min total tool time (run wall incl. model time: the bench TSVs); whole-suite wall #{V.f1(Enum.sum(for {:all, c} <- kinds, do: c.dur) / 60000)} min")
tcalls = Enum.filter(test_calls, &(&1.tool == "test"))

classes = Enum.group_by(tcalls, &V.tres/1)

for {cls, rows} <- Enum.sort_by(classes, &(-length(elem(&1, 1)))) do
  chars = rows |> Enum.map(&byte_size(&1.raw)) |> Enum.sum()
  wall = rows |> Enum.map(& &1.dur) |> Enum.sum()
  IO.puts("   #{String.pad_trailing(to_string(cls), 11)} #{String.pad_leading(to_string(length(rows)), 4)} calls  ~#{String.pad_leading(to_string(div(chars, 4)), 6)} result tokens (#{div(chars, 4 * length(rows))}/call)  #{V.f1(wall / 60000)} min wall")
end

ns = Map.get(classes, :no_summary, [])
IO.puts("   no_summary by cause: " <> inspect(Enum.frequencies_by(ns, &V.no_summary_kind/1)))

raw_tokens = tcalls |> Enum.map(&byte_size(&1.raw)) |> Enum.sum() |> div(4)

# carry: a result is re-sent on every later step; steps ~ calls/1.5 (the corpus ratio)
carry =
  for {_k, v} <- runs, reduce: 0.0 do
    acc ->
      n = length(v)
      acc + (v |> Enum.with_index() |> Enum.filter(fn {c, _} -> c.tool == "test" end) |> Enum.map(fn {c, i} -> byte_size(c.raw) / 4 * (n - i - 1) / 1.5 end) |> Enum.sum())
  end

IO.puts("   test result tokens raw ~#{raw_tokens}; carried in later prompts ~#{round(carry)} = #{V.pct(carry, prompt_tokens)} of #{prompt_tokens} prompt tokens")

# ---------------------------------------------------------------------------
IO.puts("\n== 4. footprint -> conventional test mapping vs the model's chosen scope")
IO.puts("   (delta = files edited since the run's previous test call; the existence oracle is the current test tree: a historical-tree caveat)")

{classes4, esc, esc_wall} =
  for {_k, v} <- runs, reduce: {[], 0, 0.0} do
    {acc, esc0, escw0} ->
      created = for %{tool: "write"} = c <- v, V.ok?(c), is_binary(c.a["path"]), into: MapSet.new(), do: V.rel(c.a["path"])

      {_, rows, esc1, escw1} =
        Enum.reduce(V.events(v), {MapSet.new(), [], esc0, escw0}, fn
          {:edit, _, p}, {d, rs, e, w} -> {MapSet.union(d, MapSet.new(p)), rs, e, w}
          {:mut, _}, st -> st

          {:test, c}, {d, rs, e, w} ->
            chosen = V.chosen_files(V.target(c))
            {tm, fl} = V.mapping(d, exist, created)

            cls =
              cond do
                MapSet.size(d) == 0 -> :no_new_edit
                chosen == :all -> :exceeds_all
                MapSet.size(tm) == 0 and MapSet.size(fl) == 0 -> :n_a
                MapSet.size(tm) == 0 -> :unmapped_only
                MapSet.equal?(chosen, tm) and MapSet.size(fl) == 0 -> :equal
                MapSet.subset?(tm, chosen) and MapSet.size(fl) == 0 -> :exceeds
                MapSet.subset?(tm, chosen) -> :covers_mapped_plus_unmapped
                MapSet.size(MapSet.intersection(chosen, tm)) > 0 -> :partial_miss
                true -> :disjoint_miss
              end

            # a SAFE `changed` never skips an affected test: any footprint file with no
            # conventional test (unmapped/config/priv) forces the whole suite.
            escalate = MapSet.size(d) > 0 and MapSet.size(fl) > 0
            {e2, w2} = if escalate and chosen != :all, do: {e + 1, w + 21.4 - c.dur / 1000}, else: {e, w}
            {MapSet.new(), [cls | rs], e2, w2}
        end)

      {rows ++ acc, esc1, escw1}
  end

n4 = length(classes4)

for {cls, n} <- classes4 |> Enum.frequencies() |> Enum.sort_by(&-elem(&1, 1)) do
  IO.puts("   #{String.pad_trailing(to_string(cls), 28)} #{String.pad_leading(to_string(n), 4)} #{String.pad_leading(V.pct(n, n4), 6)}")
end

eq = Enum.count(classes4, &(&1 in [:equal]))
IO.puts("   -> a `changed` scope would have been byte-equal to the model's own choice on #{eq}/#{n4} = #{V.pct(eq, n4)} of test calls (the covered share)")
IO.puts("   -> real under-scoping (partial+disjoint miss; many are a scratch tmp test the run wrote and the mapping dutifully adds): #{Enum.count(classes4, &(&1 in [:partial_miss, :disjoint_miss]))}")

IO.puts(
  "   -> a SAFE `changed` router escalates to the whole suite when the footprint holds a file with no conventional test: " <>
    "#{esc} calls the model had scoped narrower, ~+#{V.f1(esc_wall / 60)} min wall (suite median 21.4s assumed) — an increase, not a saving"
)

# ---------------------------------------------------------------------------
IO.puts("\n== 5. structured-result value")
handles = Enum.count(calls, &(&1.tool in ["handle_grep", "handle_peek"]))
test_handles = Enum.count(calls, &(&1.tool in ["handle_grep", "handle_peek"] and String.contains?(Jason.encode!(&1.a), "tc:")))
IO.puts("   handle_grep/handle_peek calls in the corpus: #{handles}; reading a test result's handle (tc:...): #{test_handles}")

after_fail =
  for {_k, v} <- runs, reduce: [] do
    acc ->
      v |> Enum.chunk_every(2, 1, :discard) |> Enum.filter(fn [a, _] -> V.tres(a) == :fail end) |> Enum.map(fn [_, b] -> b.tool end) |> Kernel.++(acc)
  end

IO.puts("   the call right after a failing test result (#{length(after_fail)}): " <> inspect(after_fail |> Enum.frequencies() |> Enum.sort_by(&-elem(&1, 1))))

# ---------------------------------------------------------------------------
IO.puts("\n== 6. 10 sampled test calls (hand-verify against the raw journal)")

all_rows =
  for {k, v} <- runs, reduce: [] do
    acc ->
      {_, rows} =
        Enum.reduce(V.events(v), {MapSet.new(), []}, fn
          {:edit, _, p}, {d, rs} -> {MapSet.union(d, MapSet.new(p)), rs}
          {:mut, _}, st -> st
          {:test, c}, {d, rs} -> {MapSet.new(), [{k, c, d} | rs]}
        end)

      Enum.reverse(rows) ++ acc
  end
  |> Enum.sort_by(fn {k, c, _} -> {k, c.rec} end)

step = max(div(length(all_rows), 10), 1)

for {k, c, d} <- all_rows |> Enum.take_every(step) |> Enum.take(10) do
  {tg, tag} = V.target(c)
  IO.puts("   #{k} t=#{c.rec} #{c.tool} target=#{inspect(tg)} tag=#{inspect(tag)} kind=#{V.scope_kind({tg, tag})} wall=#{c.dur}ms result=#{inspect(V.tres(c))}")
  IO.puts("     delta footprint since previous test: #{inspect(Enum.sort(d))}")
end

IO.puts("")
EXS

mix run /tmp/verify-census.exs
