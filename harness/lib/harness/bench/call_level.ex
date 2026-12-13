defmodule Harness.Bench.CallLevel do
  @moduledoc """
  Call-level instruments over the bench journals. Pure: runs in, numbers out.

  Per-ticket resolution is a noisy instrument (the same arm on the same tickets flips 40% of
  cells between draws; wall and tokens move 2x). The journals hold the same experiments at the
  level of the CALL: hundreds of tool calls and model calls per draw, each with a result. These
  instruments read that level, per arm. They take the run maps `Harness.Bench.CallLevel.Journal`
  builds (calls in step order, model calls, the cell's `resolved` and `wall_ms` when a TSV was
  attached) and report, with n:

    * **(a) refusal / error rate per call at the interface.** Two interface families: `:edit`
      (`apply_edit`, and the zoo's `edit`, `edit_symbol`, `edit_section`, `edit_json`) and `:exec`
      (`run`, `shell`). `errors` is every `ok: false` result; `refusals` is the contract layer's own
      rejections: `apply_edit_route:` for the router, `run_contract:` / `shell_syntax:` /
      `not_allowed:` for the two shell surfaces. (The zoo has no router, so its refusals are zero by
      construction; compare its `errors`.)
    * **(b) wasted calls.** An error is *retried* when the same intent is called again in a LATER
      model step within `window` calls (default 5); an error with no such call is *abandoned* (the
      model changed tool, or moved on). An *intent* is the edit's path, the `run` verb, or the
      shell command's head (`git status`, `mix format`, `grep`). `wasted rate` = retried errors / calls.
      An *episode* is a run of same-intent calls, each within `window` of the previous; an `ok` call
      closes it, and the episode's failed calls are that intent's **extra calls**. The mean extra
      calls per eventually-successful intent counts every success (first-try successes are 0).
    * **(c) calls and result tokens per successful mutation.** A mutation is an `ok` edit call, or an
      `ok` exec call (executed: the command was admitted and ran; its exit status is the answer, not
      a refusal), and, separately, an executed call of an effect-class verb. The calls and the
      result tokens of the whole family (failed and refused calls included) are divided by the
      successes. Result tokens are an ESTIMATE: result bytes / 4.
    * **(d) left-shift ratio (S1)**: `Harness.Intent.Ratio` over the arm's calls.
    * **(e) model-call stall share and the wall split.** A model attempt *stalled* when it never
      finished (a row stuck `streaming`) or the stall guard cut it (`stalled`); a completed call over
      60 s is *slow*. With the cell's wall: wall = model wait (completed calls) + stall wait (the
      lease or the limit the stall cost) + tool wait (the sum of tool durations: an upper bound
      when calls of one step overlap) + the unattributed rest.
    * **(f) result tokens per resolved ticket**: descriptive.

  Every proportion carries a Wilson interval (it assumes the calls are independent) and a cluster
  bootstrap over RUNS (they are not: a run is one ticket and one context). Believe the wider one.
  """

  alias Harness.Action.Catalog
  alias Harness.Bench.Interval
  alias Harness.Intent.{Ratio, Record}
  alias Harness.Loop.ResultShape

  @edit_tools ~w(apply_edit edit edit_symbol edit_section edit_json)
  @exec_tools ~w(run shell)
  @exec_refusals ~w(run_contract shell_syntax not_allowed)
  @window 5
  @slow_s 60

  @type run :: map()

  # --- the call ---------------------------------------------------------------

  @doc """
  One journaled call in the instruments' terms: `family` (`:edit`, `:exec`, nil), the intent `key`,
  `failed?`, `error_class`, `refusal?`, `success?` (an ok call of a family), `effect?` (an ok exec
  call of an effect-class verb), `tokens` (the estimate) and the call's `idx` and `step`.
  """
  @spec call(map(), non_neg_integer()) :: map()
  def call(raw, idx) do
    args = unwrap(decode(raw.args))
    body = ResultShape.body(raw.result) || %{}
    failed? = body["ok"] == false
    tool = raw.tool
    family = family(tool)
    class = if failed?, do: error_class(body["error"])

    %{
      idx: idx,
      tool: tool,
      family: family,
      key: key(family, tool, args),
      step: raw.step,
      failed?: failed?,
      error_class: class,
      refusal?: failed? and refusal?(family, tool, class),
      success?: family != nil and not failed?,
      effect?: family == :exec and not failed? and effect?(tool, args, body),
      tokens: div(byte_size(raw.result || "") + 3, 4),
      duration_ms: raw.duration_ms || 0,
      raw: raw
    }
  end

  defp family(tool) when tool in @edit_tools, do: :edit
  defp family(tool) when tool in @exec_tools, do: :exec
  defp family(_tool), do: nil

  defp key(:edit, _tool, args), do: {:edit, args["path"]}
  defp key(:exec, "run", args), do: {:exec, args["verb"]}
  defp key(:exec, "shell", args), do: {:exec, shell_head(args["command"])}
  defp key(_family, _tool, _args), do: nil

  defp refusal?(:edit, "apply_edit", class), do: class == "apply_edit_route"
  defp refusal?(:exec, _tool, class), do: class in @exec_refusals
  defp refusal?(_family, _tool, _class), do: false

  # `run` journals its verb's effect class on an executed call; a raw shell command is classified
  # through the catalog's own projection of it (the census's), and an unprojectable one is not an
  # effect-class verb.
  defp effect?("run", _args, body), do: get_in(body, ["result", "effect_class"]) == "effect"

  defp effect?("shell", args, body) do
    cwd = get_in(body, ["result", "cwd"]) || "."

    case Catalog.from_command(args["command"] || "", cwd) do
      {:ok, verb, _params} -> Catalog.effect_class(verb) == :effect
      :error -> false
    end
  end

  # The error's class: the `prefix:` the tool's error text opens with.
  defp error_class(error) when is_binary(error) do
    case Regex.run(~r/\A([a-z][a-z0-9_]*):/, error) do
      [_, class] -> class
      _ -> "other"
    end
  end

  defp error_class(_error), do: "other"

  @doc """
  A shell command's intent head: `cd <dir> &&` and leading `NAME=value` words dropped, then the
  first word, or the first two for `git` and `mix` (`git status`, `mix format`).
  """
  @spec shell_head(String.t() | nil) :: String.t()
  def shell_head(nil), do: ""

  def shell_head(command) do
    words =
      case split(command) do
        ["cd", _dir, "&&" | rest] -> rest
        other -> other
      end

    case Enum.drop_while(words, &Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*=/, &1)) do
      [head, sub | _] when head in ["git", "mix"] -> head <> " " <> sub
      [head | _] -> head
      [] -> ""
    end
  end

  # Models sometimes send a command whose quotes do not balance (a journaled call whose JSON ran
  # into the next field): the shell-like split gives up, and whitespace words still name the head.
  defp split(command) do
    case OptionParser.split(command) do
      [_ | _] = words -> words
      _ -> String.split(command)
    end
  rescue
    _ -> String.split(command)
  end

  # The journal's args are the dispatched map, bare or wrapped in `input`.
  defp unwrap(%{"input" => %{} = inner}), do: inner
  defp unwrap(%{} = args), do: args
  defp unwrap(_), do: %{}

  defp decode(text) when is_binary(text) do
    case Jason.decode(text) do
      {:ok, value} -> value
      _ -> %{}
    end
  end

  defp decode(%{} = map), do: map
  defp decode(_), do: %{}

  # --- per-run counts (the clusters) -------------------------------------------

  @doc """
  The counts of one run's `family` calls (`:edit` or `:exec`): `calls`, `errors`, `refusals`,
  `retried` (wasted), `abandoned`, `successes`, `effects`, `episodes`/`extra` (an episode per
  success, `extra` the failed calls inside them), `recovered`/`recovered_extra` (the episodes
  that needed at least one retry), and the family's result `tokens`. `calls` are `call/2` maps.
  """
  @spec family_counts([map()], :edit | :exec, pos_integer()) :: map()
  def family_counts(calls, family, window \\ @window) do
    mine = Enum.filter(calls, &(&1.family == family))
    keyed = mine |> Enum.reject(&is_nil(&1.key)) |> Enum.group_by(& &1.key)

    per_key =
      keyed
      |> Map.values()
      |> Enum.map(&key_counts(Enum.sort_by(&1, fn c -> c.idx end), window))

    sum = fn field -> per_key |> Enum.map(&Map.fetch!(&1, field)) |> Enum.sum() end

    %{
      calls: length(mine),
      errors: Enum.count(mine, & &1.failed?),
      refusals: Enum.count(mine, & &1.refusal?),
      retried: sum.(:retried),
      abandoned: Enum.count(mine, & &1.failed?) - sum.(:retried),
      successes: Enum.count(mine, & &1.success?),
      effects: Enum.count(mine, & &1.effect?),
      episodes: sum.(:episodes),
      extra: sum.(:extra),
      recovered: sum.(:recovered),
      recovered_extra: sum.(:recovered_extra),
      tokens: mine |> Enum.map(& &1.tokens) |> Enum.sum()
    }
  end

  # One intent's calls in order.
  defp key_counts(calls, window) do
    retried =
      calls
      |> Enum.with_index()
      |> Enum.count(fn {c, i} ->
        c.failed? and Enum.any?(Enum.drop(calls, i + 1), &retry?(c, &1, window))
      end)

    {episodes, extra, recovered, recovered_extra, _chain, _prev} =
      Enum.reduce(calls, {0, 0, 0, 0, 0, nil}, fn c, {eps, ex, rec, rec_ex, chain, prev} ->
        n = if prev && prev.failed? && c.idx - prev.idx <= window, do: chain, else: 0

        cond do
          c.failed? -> {eps, ex, rec, rec_ex, n + 1, c}
          n > 0 -> {eps + 1, ex + n, rec + 1, rec_ex + n, 0, c}
          true -> {eps + 1, ex, rec, rec_ex, 0, c}
        end
      end)

    %{
      retried: retried,
      episodes: episodes,
      extra: extra,
      recovered: recovered,
      recovered_extra: recovered_extra
    }
  end

  # `later` retries `earlier` when it is the same intent, within the window, in a later model step.
  defp retry?(earlier, later, window) do
    later.idx - earlier.idx <= window and later_step?(earlier.step, later.step)
  end

  defp later_step?(a, b) when is_integer(a) and is_integer(b), do: b > a
  defp later_step?(_a, _b), do: true

  # --- the arm ----------------------------------------------------------------

  @doc """
  The instruments over one arm's `runs` (`Journal` run maps). Options: `:window` (retry window, 5),
  `:iterations` and `:seed` (the bootstrap).

  Returns `%{runs, resolved_runs, calls, families: %{edit: _, exec: _}, left_shift, time, tokens,
  clusters}`; each statistic is `%{k, n, point, wilson, cluster}` (a proportion) or `%{sum, den,
  point, cluster}` (a ratio), nil-safe when its denominator is zero.
  """
  @spec arm([run()], keyword()) :: map()
  def arm(runs, opts \\ []) do
    window = opts[:window] || @window
    prepared = Enum.map(runs, &prepare/1)

    per_run =
      for p <- prepared do
        edit = family_counts(p.calls, :edit, window)
        exec = family_counts(p.calls, :exec, window)
        {p, edit, exec}
      end

    families = %{
      edit: family_stats(Enum.map(per_run, &elem(&1, 1)), opts),
      exec: family_stats(Enum.map(per_run, &elem(&1, 2)), opts)
    }

    %{
      runs: length(runs),
      resolved_runs: Enum.count(runs, &(&1.resolved == true)),
      cells_known: Enum.count(runs, &(not is_nil(&1.resolved))),
      calls: prepared |> Enum.map(&length(&1.calls)) |> Enum.sum(),
      calls_with_step: prepared |> Enum.flat_map(& &1.calls) |> Enum.count(&is_integer(&1.step)),
      families: families,
      left_shift: left_shift(prepared, opts),
      time: time(prepared, opts),
      per_run: per_run(prepared, opts),
      tokens: tokens(prepared),
      by_class: by_class(prepared)
    }
  end

  defp prepare(run) do
    calls = run.calls |> Enum.with_index() |> Enum.map(fn {raw, i} -> call(raw, i) end)
    %{run: run, calls: calls}
  end

  defp rate(pairs, opts) do
    k = pairs |> Enum.map(&elem(&1, 0)) |> Enum.sum()
    n = pairs |> Enum.map(&elem(&1, 1)) |> Enum.sum()

    %{
      k: k,
      n: n,
      point: if(n > 0, do: k / n),
      wilson: Interval.wilson(k, n),
      cluster: Interval.ratio(pairs, interval_opts(opts)),
      clusters: pairs
    }
  end

  defp ratio_stat(pairs, opts) do
    num = pairs |> Enum.map(&elem(&1, 0)) |> Enum.sum()
    den = pairs |> Enum.map(&elem(&1, 1)) |> Enum.sum()

    %{
      sum: num,
      den: den,
      point: if(den > 0, do: num / den),
      cluster: Interval.ratio(pairs, interval_opts(opts)),
      clusters: pairs
    }
  end

  defp interval_opts(opts), do: Keyword.take(opts, [:iterations, :seed])

  defp family_stats(counts, opts) do
    pair = fn num, den -> Enum.map(counts, &{Map.fetch!(&1, num), Map.fetch!(&1, den)}) end

    %{
      calls: counts |> Enum.map(& &1.calls) |> Enum.sum(),
      error_rate: rate(pair.(:errors, :calls), opts),
      refusal_rate: rate(pair.(:refusals, :calls), opts),
      wasted_rate: rate(pair.(:retried, :calls), opts),
      abandoned: counts |> Enum.map(& &1.abandoned) |> Enum.sum(),
      extra_per_success: ratio_stat(pair.(:extra, :episodes), opts),
      extra_per_recovered: ratio_stat(pair.(:recovered_extra, :recovered), opts),
      calls_per_success: ratio_stat(pair.(:calls, :successes), opts),
      tokens_per_success: ratio_stat(pair.(:tokens, :successes), opts),
      calls_per_effect: ratio_stat(pair.(:calls, :effects), opts),
      tokens_per_effect: ratio_stat(pair.(:tokens, :effects), opts),
      successes: counts |> Enum.map(& &1.successes) |> Enum.sum(),
      effects: counts |> Enum.map(& &1.effects) |> Enum.sum()
    }
  end

  # (d) `Harness.Intent.Ratio` over the arm's calls, one record per apply_edit / run call.
  defp left_shift(prepared, opts) do
    per_run =
      for %{run: run, calls: calls} <- prepared do
        records =
          for c <- calls,
              c.tool in ["apply_edit", "run"],
              record = project(run.run_key, c),
              do: record

        deterministic =
          case calls do
            [] -> 0
            _ -> Ratio.query(records, length(calls)).overall.deterministic
          end

        {deterministic, length(calls)}
      end

    rate(per_run, opts)
  end

  defp project(run_key, c) do
    Record.from_tool_call(%{
      "tool" => c.tool,
      "run_id" => run_key,
      "seq" => c.idx + 1,
      "args" => c.raw.args,
      "result" => c.raw.result
    })
  end

  # Where the per-ticket cost lives: calls, model attempts and result tokens per RUN, calls split by
  # what they are for. A per-ticket cost verdict (calls, tokens) is a sum over these.
  @groups [
    edit: @edit_tools,
    exec: @exec_tools,
    observe: ~w(read grep glob handle_grep handle_peek list_files),
    test: ~w(test diagnostics),
    write: ~w(write rewrite)
  ]

  defp group(tool) do
    Enum.find_value(@groups, :other, fn {name, tools} -> if tool in tools, do: name end)
  end

  defp per_run(prepared, opts) do
    rows =
      for %{run: run, calls: calls} <- prepared do
        by = Enum.frequencies_by(calls, &group(&1.tool))

        %{
          calls: length(calls),
          edit: Map.get(by, :edit, 0),
          exec: Map.get(by, :exec, 0),
          observe: Map.get(by, :observe, 0),
          test: Map.get(by, :test, 0),
          write: Map.get(by, :write, 0),
          other: Map.get(by, :other, 0),
          attempts: length(run.model),
          tokens: calls |> Enum.map(& &1.tokens) |> Enum.sum()
        }
      end

    for field <- [:calls, :edit, :exec, :observe, :test, :write, :other, :attempts, :tokens],
        into: %{} do
      {field, ratio_stat(Enum.map(rows, &{Map.fetch!(&1, field), 1}), opts)}
    end
  end

  # (e) the model attempts and the wall split.
  defp time(prepared, opts) do
    per_run = Enum.map(prepared, &run_time/1)

    attempts = per_run |> Enum.map(& &1.attempts) |> Enum.sum()
    stalled = per_run |> Enum.map(& &1.stalled) |> Enum.sum()
    slow = per_run |> Enum.map(& &1.slow) |> Enum.sum()
    timed = Enum.filter(per_run, & &1.wall_s)

    share = fn field ->
      ratio_stat(Enum.map(timed, &{Map.fetch!(&1, field), &1.wall_s}), opts)
    end

    %{
      attempts: attempts,
      stalled_share: rate(Enum.map(per_run, &{&1.stalled, &1.attempts}), opts),
      slow_share: rate(Enum.map(per_run, &{&1.slow, &1.attempts}), opts),
      stalled: stalled,
      slow: slow,
      open_stalls: per_run |> Enum.map(& &1.open) |> Enum.sum(),
      timed_runs: length(timed),
      wall_per_run: ratio_stat(Enum.map(timed, &{&1.wall_s, 1}), opts),
      wall_s: timed |> Enum.map(& &1.wall_s) |> Enum.sum(),
      model_s: timed |> Enum.map(& &1.model_s) |> Enum.sum(),
      stall_s: timed |> Enum.map(& &1.stall_s) |> Enum.sum(),
      tool_s: timed |> Enum.map(& &1.tool_s) |> Enum.sum(),
      model_share: share.(:model_s),
      stall_share: share.(:stall_s),
      tool_share: share.(:tool_s)
    }
  end

  defp run_time(%{run: run, calls: calls}) do
    rows = run.model

    # A call still in flight when the run's deadline cut it ends after the wall does (the local
    # 27B's last call can run minutes past a 45-minute cap): every wait is clipped to the wall,
    # measured from the first model call's start.
    deadline =
      case {rows, run.wall_ms} do
        {[first | _], wall} when is_integer(wall) -> first.started_at + wall / 1000
        _ -> nil
      end

    clip = fn started, seconds ->
      if deadline, do: max(0.0, min(seconds, deadline - started)), else: seconds
    end

    {model_s, stall_s, stalled, slow, open} =
      rows
      |> Enum.with_index()
      |> Enum.reduce({0.0, 0.0, 0, 0, 0}, fn {row, i}, {m, s, st, sl, op} ->
        dur = row.duration_us && row.duration_us / 1.0e6
        next = Enum.at(rows, i + 1)

        cond do
          row.status == "streaming" and next ->
            {m, s + clip.(row.started_at, next.started_at - row.started_at), st + 1, sl, op}

          row.status == "streaming" ->
            {m, s, st + 1, sl, op + 1}

          row.stalled ->
            {m, s + clip.(row.started_at, dur || 0.0), st + 1, sl, op}

          row.status == "completed" and dur ->
            {m + clip.(row.started_at, dur), s, st, sl + if(dur > @slow_s, do: 1, else: 0), op}

          true ->
            {m, s, st, sl, op}
        end
      end)

    %{
      attempts: length(rows),
      stalled: stalled,
      slow: slow,
      open: open,
      model_s: model_s,
      stall_s: stall_s,
      tool_s: calls |> Enum.map(& &1.duration_ms) |> Enum.sum() |> Kernel./(1000),
      wall_s: run.wall_ms && run.wall_ms / 1000
    }
  end

  # (f) result tokens, descriptive.
  defp tokens(prepared) do
    per_run =
      Enum.map(prepared, fn %{run: run, calls: calls} ->
        {run, calls |> Enum.map(& &1.tokens) |> Enum.sum()}
      end)

    total = per_run |> Enum.map(&elem(&1, 1)) |> Enum.sum()
    resolved = Enum.filter(per_run, fn {run, _} -> run.resolved == true end)
    other = Enum.filter(per_run, fn {run, _} -> run.resolved == false end)
    resolved_sum = resolved |> Enum.map(&elem(&1, 1)) |> Enum.sum()
    other_sum = other |> Enum.map(&elem(&1, 1)) |> Enum.sum()

    %{
      total: total,
      resolved_runs: length(resolved),
      per_resolved: if(resolved != [], do: total / length(resolved)),
      per_resolved_run: if(resolved != [], do: resolved_sum / length(resolved)),
      per_unresolved_run: if(other != [], do: other_sum / length(other))
    }
  end

  # Error classes by tool, for the breakdown tables.
  defp by_class(prepared) do
    prepared
    |> Enum.flat_map(& &1.calls)
    |> Enum.filter(&(&1.family != nil))
    |> Enum.frequencies_by(fn c ->
      {c.family, c.tool, (c.failed? && c.error_class) || "ok"}
    end)
  end

  # --- comparing two arms -------------------------------------------------------

  @doc """
  The paired reading of `base` against `test` (two `arm/2` reports): one row per instrument,
  `%{name, base, test, diff, lo, hi, excludes_zero?}`, the difference `test - base` with the
  cluster-bootstrap interval (each arm's runs resampled independently).
  """
  @spec compare(map(), map(), keyword()) :: [map()]
  def compare(base, test, opts \\ []) do
    rows =
      for family <- [:edit, :exec],
          {label, field} <- [
            {"error rate", :error_rate},
            {"refusal rate", :refusal_rate},
            {"wasted-call rate", :wasted_rate},
            {"extra calls per successful intent", :extra_per_success},
            {"calls per success", :calls_per_success},
            {"result tokens per success (est)", :tokens_per_success}
          ] do
        {"#{family} #{label}", get_in(base, [:families, family, field]),
         get_in(test, [:families, family, field])}
      end

    rows =
      rows ++
        [
          {"left-shift ratio", base.left_shift, test.left_shift},
          {"tool calls per run", base.per_run.calls, test.per_run.calls},
          {"edit-family calls per run", base.per_run.edit, test.per_run.edit},
          {"exec-family calls per run", base.per_run.exec, test.per_run.exec},
          {"read/grep/glob calls per run", base.per_run.observe, test.per_run.observe},
          {"test/diagnostics calls per run", base.per_run.test, test.per_run.test},
          {"model attempts per run", base.per_run.attempts, test.per_run.attempts},
          {"result tokens (est) per run", base.per_run.tokens, test.per_run.tokens},
          {"wall per run (s)", base.time.wall_per_run, test.time.wall_per_run},
          {"model-attempt stall share", base.time.stalled_share, test.time.stalled_share},
          {"model wait share of wall", base.time.model_share, test.time.model_share},
          {"stall wait share of wall", base.time.stall_share, test.time.stall_share},
          {"tool wait share of wall", base.time.tool_share, test.time.tool_share}
        ]

    for {name, a, b} <- rows do
      d = Interval.difference(a.clusters, b.clusters, interval_opts(opts))

      %{
        name: name,
        base: a.point,
        test: b.point,
        diff: d.point,
        lo: d.lo,
        hi: d.hi,
        excludes_zero?: d.lo != nil and (d.lo > 0 or d.hi < 0)
      }
    end
  end

  # --- the instrument's own noise ------------------------------------------------------------

  @doc """
  The calibration of `compare/3`'s `excludes_zero?` mark: compare every pair of `arms` (`[{id,
  report}]`) that run the SAME interface and count, per instrument row, the pairs whose cluster
  interval excludes zero. Arms of one interface differ only by draw, so a mark here is a false
  alarm: the flagged share is the instrument's empirical type-I rate over run-level heterogeneity,
  which a nominal 95% interval does not know about. Returns `[%{name, pairs, flagged}]`.
  """
  @spec noise([{String.t(), map()}], keyword()) :: [map()]
  def noise(arms, opts \\ []) do
    pairs =
      for {{a, ra}, i} <- Enum.with_index(arms),
          {{b, rb}, j} <- Enum.with_index(arms),
          j > i,
          do: {a, ra, b, rb}

    pairs
    |> Enum.flat_map(fn {_a, ra, _b, rb} -> compare(ra, rb, opts) end)
    |> Enum.group_by(& &1.name)
    |> Enum.map(fn {name, rows} ->
      measured = Enum.filter(rows, &(&1.lo != nil))
      %{name: name, pairs: length(measured), flagged: Enum.count(measured, & &1.excludes_zero?)}
    end)
    |> Enum.sort_by(& &1.name)
  end

  # --- hand-check samples -------------------------------------------------------

  @doc """
  `n` deterministic sample lines for one instrument, to check the replay's classification against
  the raw journal rows by hand. `kind` is one of `:refusals` (a), `:retried` (b), `:successes` (c),
  `:left_shift` (d), `:stalls` (e), `:tokens` (f). Each line names the run, the call's position and
  tool, what the instrument made of it, and the head of the raw result. The sample is the `n` rows
  with the smallest md5 of `run_key:idx` (stable across runs of the replay).
  """
  @spec samples([run()], atom(), pos_integer()) :: [String.t()]
  def samples(runs, kind, n) do
    prepared = Enum.map(runs, &prepare/1)

    case kind do
      :stalls ->
        for run <- runs,
            {row, i} <- Enum.with_index(run.model),
            row.status == "streaming" or row.stalled or
              (row.duration_us || 0) > @slow_s * 1_000_000 do
          {"#{run.run_key}:m#{i}",
           "#{run.run_key} model row #{i}: status=#{row.status} stalled=#{row.stalled} duration_us=#{row.duration_us} started_at=#{row.started_at}"}
        end
        |> take_sample(n)

      _ ->
        for %{run: run, calls: calls} <- prepared,
            c <- calls,
            match_kind?(kind, c, calls, @window) do
          {"#{run.run_key}:#{c.idx}", sample_line(kind, run, c)}
        end
        |> take_sample(n)
    end
  end

  defp match_kind?(:errors, c, _calls, _w), do: c.family != nil and c.failed?

  defp match_kind?(:retried, c, calls, w),
    do:
      c.failed? and c.key != nil and
        Enum.any?(calls, &(&1.key == c.key and &1.idx > c.idx and retry?(c, &1, w)))

  defp match_kind?(:successes, c, _calls, _w), do: c.success?
  defp match_kind?(:left_shift, c, _calls, _w), do: c.tool in ["apply_edit", "run"]
  defp match_kind?(:tokens, c, _calls, _w), do: c.family != nil

  defp sample_line(kind, run, c) do
    head = (c.raw.result || "") |> String.slice(0, 110) |> String.replace("\n", " ")

    extra =
      case kind do
        :left_shift ->
          case project(run.run_key, c) do
            nil -> ""
            r -> " -> #{r.decision_point}"
          end

        :retried ->
          later = Enum.find_value(run_calls(run), &nil_unless_retry(&1, c))
          if later, do: " -> retried by call #{later.idx} (step #{inspect(later.step)})", else: ""

        _ ->
          ""
      end

    "#{run.run_key} call #{c.idx} step=#{inspect(c.step)} #{c.tool} key=#{inspect(c.key)} failed=#{c.failed?} class=#{inspect(c.error_class)} refusal=#{c.refusal?} success=#{c.success?} effect=#{c.effect?} tokens=#{c.tokens}#{extra}\n      result: #{head}"
  end

  defp run_calls(run),
    do: run.calls |> Enum.with_index() |> Enum.map(fn {raw, i} -> call(raw, i) end)

  defp nil_unless_retry(candidate, c),
    do:
      if(candidate.key == c.key and candidate.idx > c.idx and retry?(c, candidate, @window),
        do: candidate
      )

  defp take_sample(rows, n) do
    rows
    |> Enum.sort_by(fn {id, _line} -> :crypto.hash(:md5, id) end)
    |> Enum.take(n)
    |> Enum.map(&elem(&1, 1))
  end
end
