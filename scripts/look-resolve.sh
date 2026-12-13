#!/usr/bin/env bash
# look-resolve.sh — LOOK census Q5: what the kit's OWN code can
# already resolve, symbol -> file:line, with no new index. READ-ONLY, no model
# call. Replays the journaled definition-shaped greps (`defmodule X`,
# `def name`, ...) through the code a `definition` lookup would use:
#
#   module -> file   Harness.Intent.Observation.compile/1 (Elixir's file-naming
#                    convention over a declared file index; unique or refused)
#   name   -> span   AshAgentTools.CodeSubjects.ElixirSource.extract/2 — the
#                    units `read`'s outline and Harness.Edit.Symbol.locate/3
#                    (the apply_edit symbol router) are built on
#
# and checks each resolution against the journaled grep's own hit lines (the
# model's answer at the time): resolved AND the hit is the unit's first line.
#
#   scripts/look-census.sh dump > /tmp/journal.jsonl     # (host with postgres)
#   cp /tmp/journal.jsonl <repo>/.jobs/look-journal.jsonl # visible in the app container as /workspace/.jobs/
#   bin/devc.sh exec bash scripts/look-resolve.sh /workspace/.jobs/look-journal.jsonl
#
# Files are read from the checkout this runs in (main), not the corpus
# commit: a unit the corpus saw but main has since changed shows as
# unresolved, so the numbers are a floor.
set -euo pipefail
JOURNAL="${1:?usage: look-resolve.sh <journal.jsonl> [lib-dir]}"
LIB="${2:-/workspace/harness}"
cd "$LIB"
[ -d "$PWD/deps/ash_induction" ] || timeout 600 mix deps.get > /tmp/look-resolve-depsget.log 2>&1

cat > /tmp/look-resolve.exs <<'EXS'
journal = System.argv() |> hd()
root = Path.expand("..")

draws = [
  {"coder-bench-wall", 1796941103, 1796943536}, {"coder-bench-intent", 1796944002, 1796946088},
  {"coder-bench-wall", 1796949240, 1796951140}, {"coder-bench-zoo", 1796951424, 1796953579},
  {"coder-bench-clauses", 1797009413, 1797014676}, {"coder-bench-wall", 1797008411, 1797012834},
  {"coder-bench-wall", 1797023960, 1797025830}, {"coder-bench-catalog", 1797026042, 1797027314},
  {"coder-bench-wall", 1797044083, 1797045930}, {"coder-bench-catalog", 1797046084, 1797047767}
]

in_draws? = fn row ->
  [_, n] = Regex.run(~r/-(\d+)$/, row["run_key"])
  n = String.to_integer(n)
  Enum.any?(draws, fn {k, lo, hi} -> row["agent_key"] == k and n >= lo and n <= hi end)
end

greps =
  journal
  |> File.stream!()
  |> Stream.filter(&String.starts_with?(&1, "{"))
  |> Stream.map(&Jason.decode!/1)
  |> Stream.filter(&(&1["tool"] == "grep" and in_draws?.(&1)))
  |> Enum.map(fn row ->
    args = Jason.decode!(row["args"] || "{}")
    res = (row["result"] && Jason.decode(row["result"])) |> then(fn {:ok, m} -> m; _ -> %{} end)
    files = (res["result"] || %{})["files"] || []
    hits = for f <- files, m <- f["matches"], do: {f["path"], m["line"]}
    Map.merge(row, %{"a" => args, "ok" => res["ok"] == true, "hits" => hits})
  end)
  |> Enum.filter(& &1["ok"])

index =
  for pattern <- ["harness/lib/**/*.ex", "harness/test/**/*.exs", "harness/deps/*/lib/**/*.ex", "vendor/*/lib/**/*.ex"],
      path <- Path.wildcard(Path.join(root, pattern)),
      do: Path.relative_to(path, root)

defalt = ~r/^\s*(defmodule|defp?|defmacrop?|defdelegate|defguardp?|defimpl|defprotocol|@callback|@spec)\b\s*([A-Za-z_][\w.?!]*)?/
alts = fn p -> Regex.split(~r/(?<!\\)\|/, p) end
unescape = fn x -> x |> String.replace("\\b", "") |> String.replace(~r/\\(.)/, "\\1") |> String.trim() end

# The pure part of a `definition` lookup: parse one alternative, resolve it.
resolve = fn alt, scope, hits ->
  case Regex.run(defalt, unescape.(alt)) do
    [_, "defmodule", name] when name != "" ->
      %{compiled: c} = Harness.Intent.Observation.compile(%{ticket: name, files: index})
      case c do
        [%{path: path}] -> if Enum.any?(hits, fn {p, _} -> p == path end), do: :verified, else: :resolved_unverified
        _ -> :unresolved
      end

    [_, kw, name] when kw in ~w(def defp defmacro defmacrop) and name != "" ->
      files =
        cond do
          is_nil(scope) or scope == "" -> []
          File.regular?(Path.join(root, scope)) -> [scope]
          File.dir?(Path.join(root, scope)) ->
            Path.wildcard(Path.join([root, scope, "**/*.{ex,exs}"])) |> Enum.map(&Path.relative_to(&1, root)) |> Enum.take(400)
          true -> []
        end

      found =
        for f <- files,
            {:ok, text} <- [File.read(Path.join(root, f))],
            {:ok, units, _} <- [AshAgentTools.CodeSubjects.ElixirSource.extract(text, f)],
            u <- units,
            u.kind == :function,
            String.ends_with?(hd(String.split(u.name_path, "/")), "." <> name) do
          {f, u.span.start_line, u.span.end_line}
        end

      cond do
        found == [] -> :unresolved
        Enum.any?(found, fn {f, s, e} -> Enum.any?(hits, fn {p, l} -> p == f and l >= s and l <= e end) end) -> :verified
        true -> :resolved_unverified
      end

    _ ->
      :unnamed
  end
end

defs =
  for g <- greps,
      al = alts.(g["a"]["pattern"] || ""),
      al != [],
      Enum.all?(al, &Regex.match?(defalt, unescape.(&1))) do
    results = Enum.map(al, &resolve.(&1, g["a"]["path"], g["hits"]))

    status =
      cond do
        Enum.any?(results, &(&1 == :unnamed)) -> :unnamed
        Enum.all?(results, &(&1 == :verified)) -> :verified
        Enum.all?(results, &(&1 in [:verified, :resolved_unverified])) -> :resolved_unverified
        true -> :unresolved
      end

    {g, status}
  end

IO.puts("== definition-shaped greps in the draws (every arm, ds95..ds121): #{length(defs)} of #{length(greps)} ok greps")
for {s, n} <- defs |> Enum.frequencies_by(&elem(&1, 1)) |> Enum.sort(), do: IO.puts("   #{s}: #{n}")
IO.puts("   (verified = the kit's own resolution lands on a hit line the grep returned; unnamed = a bare `def`)")
IO.puts("")
IO.puts("== 10 sampled resolutions (hand-verify against the journal rows)")
for {g, status} <- defs |> Enum.sort_by(&elem(&1, 0)["run_key"]) |> Enum.take_every(max(div(length(defs), 10), 1)) |> Enum.take(10) do
  IO.puts("   #{g["run_key"]} | grep #{inspect(g["a"]["pattern"])} path=#{inspect(g["a"]["path"])} -> #{status}; grep hits: #{inspect(Enum.take(g["hits"], 3))}")
end
EXS

mix run --no-start /tmp/look-resolve.exs "$JOURNAL"
