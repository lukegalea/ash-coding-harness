defmodule Harness.Bench.CallLevel.Corpora do
  @moduledoc """
  The journal windows of the draws the call-level instruments read.

  A corpus is ONE arm of ONE draw: the runs of `agent_key` whose run key's trailing epoch lies in
  `lo..hi` in the journal of `host` (`"gate"`: the gate host's `harness_dev`; `"local"`: the box's).
  Arms of one draw often share an agent key (`coder-bench-wall` carries the baseline arm of nearly
  every draw), so the epoch window is what tells them apart, as in `scripts/intent-ratio.sh`. The
  windows below are exact: each is the min and max run key of that arm's cells in the draw's TSV
  (`check_detail`'s `run=`), and the count of journaled runs in the window equals the arm's cells
  that reached a run (checked when the script runs).

  `edit` names the arm's edit interface (`:zoo`: edit / edit_symbol / edit_section / edit_json;
  `:apply_edit`: the intent-level tool) and `exec` its shell interface (`:shell`: the raw tool behind
  the allow-list fence; `:catalog`: the typed `run` tool). `model` is the draw's model: arms are only
  ever compared inside one draw (same model, same tickets, same night).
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

  @ds "deepseek-v41-flash"
  @q27 "qwen38-27b (cloud)"
  @local "local 27B (local serve)"

  @corpora [
    # ds71, ds81, ds90: the edit-policy and structured-edit arms, four-tool zoo.
    {"ds71-base", "ds71", "harness", "gate", "coder-bench-wall", 1_796_818_079, 1_796_818_799,
     :zoo, :shell, @ds},
    {"ds71-struct", "ds71", "harness-struct", "gate", "coder-bench-struct", 1_796_819_071,
     1_796_820_066, :zoo_struct, :shell, @ds},
    {"ds81-base", "ds81", "harness", "gate", "coder-bench-wall", 1_796_923_752, 1_796_926_604,
     :zoo, :shell, @ds},
    {"ds81-nudge", "ds81", "harness-nudge", "gate", "coder-bench-nudge", 1_796_926_833,
     1_796_928_538, :zoo_nudge, :shell, @ds},
    {"ds81-struct", "ds81", "harness-struct", "gate", "coder-bench-struct", 1_796_928_754,
     1_796_931_706, :zoo_struct, :shell, @ds},
    {"ds90-base", "ds90", "harness", "gate", "coder-bench-wall", 1_796_934_757, 1_796_936_597,
     :zoo, :shell, @ds},
    {"ds90-nudge", "ds90", "harness-nudge", "gate", "coder-bench-nudge", 1_796_936_711,
     1_796_938_707, :zoo_nudge, :shell, @ds},
    # ds95 and ds100: apply_edit against the four-tool zoo.
    {"ds95-zoo", "ds95", "harness", "gate", "coder-bench-wall", 1_796_941_103, 1_796_943_536,
     :zoo, :shell, @ds},
    {"ds95-apply", "ds95", "harness-intent", "gate", "coder-bench-intent", 1_796_944_002,
     1_796_946_088, :apply_edit, :shell, @ds},
    {"ds100-apply", "ds100", "harness", "gate", "coder-bench-wall", 1_796_949_240, 1_796_951_140,
     :apply_edit, :shell, @ds},
    {"ds100-zoo", "ds100", "harness-zoo", "gate", "coder-bench-zoo", 1_796_951_424, 1_796_953_579,
     :zoo, :shell, @ds},
    # ds106, the clauses draw. Both arms run apply_edit and the raw shell; extra shell-arm and apply_edit data.
    {"ds106-base", "ds106", "harness", "gate", "coder-bench-wall", 1_797_011_212, 1_797_012_834,
     :apply_edit, :shell, @ds},
    {"ds106-clauses", "ds106", "harness-clauses", "gate", "coder-bench-clauses", 1_797_013_081,
     1_797_014_676, :apply_edit, :shell, @ds},
    # ds115, ds121: the command catalog against the raw shell, DeepSeek.
    {"ds115-shell", "ds115", "harness", "gate", "coder-bench-wall", 1_797_023_960, 1_797_025_830,
     :apply_edit, :shell, @ds},
    {"ds115-catalog", "ds115", "harness-catalog", "gate", "coder-bench-catalog", 1_797_026_042,
     1_797_027_314, :apply_edit, :catalog, @ds},
    {"ds121-shell", "ds121", "harness", "gate", "coder-bench-wall", 1_797_044_083, 1_797_045_930,
     :apply_edit, :shell, @ds},
    {"ds121-catalog", "ds121", "harness-catalog", "gate", "coder-bench-catalog", 1_797_046_084,
     1_797_047_767, :apply_edit, :catalog, @ds},
    # The local model, on the local-model box's journal.
    {"local-catalog", "9", "harness", "local", "coder-bench-wall", 1_797_049_587, 1_797_067_167,
     :apply_edit, :catalog, @local},
    {"local-shell", "9", "harness-shell", "local", "coder-bench-wall", 1_797_068_210,
     1_797_086_973, :apply_edit, :shell, @local},
    # Later single-arm draws, catalog ON by default: more `run` calls for the refusal census.
    {"ds130", "ds130", "harness", "gate", "coder-bench-wall", 1_797_051_273, 1_797_058_200,
     :apply_edit, :catalog, @ds},
    {"ds140", "ds140", "harness", "gate", "coder-bench-wall", 1_797_058_602, 1_797_061_582,
     :apply_edit, :catalog, @ds},
    {"ds150", "ds150", "harness", "gate", "coder-bench-wall", 1_797_062_406, 1_797_063_817,
     :apply_edit, :catalog, @ds},
    {"dsw1", "dsw1", "harness", "gate", "coder-bench-wall", 1_797_064_996, 1_797_075_169,
     :apply_edit, :catalog, @q27},
    # dsdc1: sibling edits of one file serialized per path and rebased; DeepSeek, catalog ON.
    {"dsdc1", "dsdc1", "harness", "gate", "coder-bench-wall", 1_797_094_815, 1_797_096_796,
     :apply_edit, :catalog, @ds},
    # dswa: the catalog against the raw shell on the cloud 27B.
    {"dswa-catalog", "dswa", "harness", "gate", "coder-bench-wall", 1_797_075_626, 1_797_082_989,
     :apply_edit, :catalog, @q27},
    {"dswa-shell", "dswa", "harness-shell", "gate", "coder-bench-wall", 1_797_084_980,
     1_797_090_193, :apply_edit, :shell, @q27}
  ]

  @doc "Every corpus, in draw order."
  @spec all() :: [t()]
  def all do
    for {id, draw, arm, host, agent_key, lo, hi, edit, exec, model} <- @corpora do
      %{
        id: id,
        draw: draw,
        arm: arm,
        host: host,
        agent_key: agent_key,
        lo: lo,
        hi: hi,
        edit: edit,
        exec: exec,
        model: model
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

  @doc "The run key's trailing epoch (`bench-h1-pool-probe-1797045358` is 1797045358)."
  @spec epoch(String.t()) :: {:ok, pos_integer()} | :error
  def epoch(run_key) do
    case Regex.run(~r/-(\d+)\z/, run_key) do
      [_, digits] -> {:ok, String.to_integer(digits)}
      _ -> :error
    end
  end

  @doc """
  The comparisons the programme's verdicts rest on, as `{name, base_id, test_id}` (`test` is the
  arm the change introduced): the zoo against apply_edit (ds95, ds100), the raw shell against the
  catalog (ds115, ds121, the local-model draw, dswa), and the EditPolicy nudge and the forced structured tools
  against the baseline (ds71, ds81, ds90).
  """
  @spec pairs() :: [{String.t(), String.t(), String.t()}]
  def pairs do
    [
      {"zoo vs apply_edit (ds95)", "ds95-zoo", "ds95-apply"},
      {"zoo vs apply_edit (ds100)", "ds100-zoo", "ds100-apply"},
      {"shell vs catalog (ds115)", "ds115-shell", "ds115-catalog"},
      {"confirm: shell vs catalog (ds121)", "ds121-shell", "ds121-catalog"},
      {"local model: shell vs catalog, local 27B", "local-shell", "local-catalog"},
      {"shell vs catalog, cloud 27B (dswa)", "dswa-shell", "dswa-catalog"},
      {"baseline vs EditPolicy nudge (ds81)", "ds81-base", "ds81-nudge"},
      {"baseline vs EditPolicy nudge (ds90)", "ds90-base", "ds90-nudge"},
      {"baseline vs forced structured tools (ds81)", "ds81-base", "ds81-struct"},
      {"baseline vs forced structured tools (ds71)", "ds71-base", "ds71-struct"},
      {"sibling rebase and path lock (ds130 vs dsdc1)", "ds130", "dsdc1"}
    ]
  end

  @doc """
  Pooled comparisons: `{name, base_ids, test_ids}`. Pooling adds draws of the same arm pair on the
  same model, so the clusters (runs) pool and the interval tightens by the extra runs only.
  """
  @spec pooled() :: [{String.t(), [String.t()], [String.t()]}]
  def pooled do
    [
      {"apply_edit vs zoo, DeepSeek (ds95 + ds100)", ["ds95-zoo", "ds100-zoo"],
       ["ds95-apply", "ds100-apply"]},
      {"catalog vs shell, DeepSeek (ds115 + ds121)", ["ds115-shell", "ds121-shell"],
       ["ds115-catalog", "ds121-catalog"]},
      {"EditPolicy nudge vs baseline, DeepSeek (ds81 + ds90)", ["ds81-base", "ds90-base"],
       ["ds81-nudge", "ds90-nudge"]},
      {"sibling rebase and path lock vs the catalog-ON draws before it (ds130 + ds140 + ds150 vs dsdc1)",
       ["ds130", "ds140", "ds150"], ["dsdc1"]}
    ]
  end

  @doc """
  Sets of arms that ran the SAME interface, `{name, family, ids}`: any difference between two of
  them is draw-to-draw noise (the tickets, model and code of the interface are the same), so the
  share of pairs an instrument flags is its false-alarm rate (`CallLevel.noise/2`). The edit set is
  every 11-ticket apply_edit arm before the  declaration change; the shell set is every arm that
  ran the raw shell on the pre-fix journals; the catalog set every arm that ran `run`.
  """
  @spec noise_sets() :: [{String.t(), :edit | :exec, [String.t()]}]
  def noise_sets do
    [
      {"apply_edit, pre-declaration-change (8 arms)", :edit,
       ~w(ds95-apply ds100-apply ds106-base ds106-clauses ds115-shell ds115-catalog ds121-shell ds121-catalog)},
      {"raw shell, DeepSeek (9 arms)", :exec,
       ~w(ds71-base ds81-base ds90-base ds95-zoo ds100-zoo ds106-base ds106-clauses ds115-shell ds121-shell)},
      {"catalog run, DeepSeek 11-ticket draws (4 arms)", :exec,
       ~w(ds115-catalog ds121-catalog ds130 ds150)}
    ]
  end
end
