defmodule Harness.Bench.CallLevel.Corpora do
  @moduledoc """
  The journal windows of the draws the call-level instruments read.

  A corpus is ONE arm of ONE draw: the runs of `agent_key` whose run key's trailing epoch lies in
  `lo..hi` in the journal of `host` (a label the replay command line maps to a dump file). Arms of
  one draw often share an agent key (`coder-bench-wall` carries the baseline arm of nearly every
  draw), so the epoch window is what tells them apart. A window is the min and max run key of that
  arm's cells in the draw's TSV (`check_detail`'s `run=`).

  The table is DATA, read at run time from a JSON file: `HARNESS_CORPORA_FILE`, else
  `priv/bench/corpora.json` when present, else `priv/bench/corpora.example.json` (two invented
  entries showing the shape). Keep the real table beside your journals, not in the repository.

      {"corpora": [{"id": "a-base", "draw": "A", "arm": "harness", "host": "host-a",
                    "agent_key": "coder-bench-wall", "lo": 1000000000, "hi": 1000000999,
                    "edit": "apply_edit", "exec": "catalog", "model": "some-model"}],
       "pairs": [["A: base vs test", "a-base", "a-test"]],
       "pooled": [["pooled", ["a-base"], ["a-test"]]],
       "noise_sets": [["same-interface arms", "edit", ["a-base", "a-test"]]]}

  `edit` is the arm's edit interface (`zoo`: edit / edit_symbol / edit_section / edit_json;
  `apply_edit`: the intent-level tool; `zoo_nudge`, `zoo_struct` for the steering arms) and `exec`
  its shell interface (`shell`: the raw tool behind the allow-list fence; `catalog`: the typed
  `run` tool). `model` is the draw's model: arms are only ever compared inside one draw.
  """

  @type t :: %{
          id: String.t(),
          draw: String.t(),
          arm: String.t(),
          host: String.t(),
          agent_key: String.t(),
          lo: pos_integer(),
          hi: pos_integer(),
          edit: :zoo | :apply_edit | :zoo_nudge | :zoo_struct,
          exec: :shell | :catalog,
          model: String.t()
        }

  @edits %{
    "zoo" => :zoo,
    "apply_edit" => :apply_edit,
    "zoo_nudge" => :zoo_nudge,
    "zoo_struct" => :zoo_struct
  }
  @execs %{"shell" => :shell, "catalog" => :catalog}

  @doc "The table file in use."
  @spec path() :: Path.t()
  def path do
    priv = :code.priv_dir(:harness) |> to_string() |> Path.join("bench")

    cond do
      file = System.get_env("HARNESS_CORPORA_FILE") -> file
      File.exists?(Path.join(priv, "corpora.json")) -> Path.join(priv, "corpora.json")
      true -> Path.join(priv, "corpora.example.json")
    end
  end

  defp table, do: path() |> File.read!() |> Jason.decode!()

  @doc "Every corpus, in the table's order."
  @spec all() :: [t()]
  def all do
    for c <- table()["corpora"] || [] do
      %{
        id: c["id"],
        draw: c["draw"],
        arm: c["arm"],
        host: c["host"],
        agent_key: c["agent_key"],
        lo: c["lo"],
        hi: c["hi"],
        edit: Map.fetch!(@edits, c["edit"]),
        exec: Map.fetch!(@execs, c["exec"]),
        model: c["model"]
      }
    end
  end

  @doc "The corpus with this id, or nil."
  @spec get(String.t()) :: t() | nil
  def get(id), do: Enum.find(all(), &(&1.id == id))

  @doc """
  The runs of `corpus` in `runs` (`Journal.build/1`'s map): the corpus's agent key, its epoch window
  (the run key's trailing digits), ordered by run key.
  """
  @spec runs(t(), %{String.t() => map()}) :: [map()]
  def runs(corpus, runs) do
    runs
    |> Map.values()
    |> Enum.filter(fn run ->
      run.agent_key == corpus.agent_key and
        match?({:ok, epoch} when epoch >= corpus.lo and epoch <= corpus.hi, epoch(run.run_key))
    end)
    |> Enum.sort_by(& &1.run_key)
  end

  @doc "The run key's trailing epoch (`bench-some-ticket-1700000000` is 1700000000)."
  @spec epoch(String.t()) :: {:ok, pos_integer()} | :error
  def epoch(run_key) do
    case Regex.run(~r/-(\d+)\z/, run_key) do
      [_, digits] -> {:ok, String.to_integer(digits)}
      _ -> :error
    end
  end

  @doc "The table's comparisons, as `{name, base_id, test_id}` (`test` is the arm the change introduced)."
  @spec pairs() :: [{String.t(), String.t(), String.t()}]
  def pairs, do: for([name, base, test] <- table()["pairs"] || [], do: {name, base, test})

  @doc """
  Pooled comparisons: `{name, base_ids, test_ids}`. Pooling adds draws of the same arm pair on the
  same model, so the clusters (runs) pool and the interval tightens by the extra runs only.
  """
  @spec pooled() :: [{String.t(), [String.t()], [String.t()]}]
  def pooled,
    do: for([name, base, test] <- table()["pooled"] || [], do: {name, base, test})

  @doc """
  Sets of arms that ran the SAME interface, `{name, family, ids}`: any difference between two of
  them is draw-to-draw noise, so the share of pairs an instrument flags is its false-alarm rate
  (`CallLevel.noise/2`).
  """
  @spec noise_sets() :: [{String.t(), :edit | :exec, [String.t()]}]
  def noise_sets do
    for [name, family, ids] <- table()["noise_sets"] || [] do
      {name, String.to_existing_atom(family), ids}
    end
  end
end
