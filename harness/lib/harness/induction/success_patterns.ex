defmodule Harness.Induction.SuccessPatterns do
  @moduledoc """
  The success-pattern laws: templates mined from the corpora's
  COMPLETED, RESOLVED bench runs — a new mission that resembles past solved
  ones starts from their pattern (which checks ran, what the edits looked
  like, what envelope it needed), not from zero.

  The premise is SPEED: a seeded run's record row carries the matched
  template's suggested envelope and expected mechanism distribution as a
  PRIOR — for the run's own meters' context and the operator's review. It is
  NOT injected prompt text (S3's cost lesson: prompt content must earn its
  place in a draw) and NOT an auto-tuned envelope (the meters are never
  written). The row is one Intent-surface record (`success_pattern.seed`,
  kind `:observation`, S1's join key), so everything joins on
  `(decision_point, run_id, seq)` like the rest of the plane.

  Doctrine unchanged: the kernel proposes (`mine/2`, pure over its
  arguments), declarations decide (the bench draw, then a person recording
  the set as `:success_patterns_set`). The application path runs only when
  the `:success_patterns` flag is on AND a person has recorded the set —
  and it writes one row, nothing else. Expiry is a check, not a process:
  `expire/2` reads recorded draws and names the templates a later, larger
  draw refutes (seeded runs materially slower or worse) — the same ladder
  S3's clause expiry runs.

  Mining inputs are one map per run: the run key, the ticket's check kind
  (`:script` | `:suite`, from the ticket's own `check:` declaration), its
  resolution, envelope (wall, calls, tokens) and the journal facts (the
  apply_edit mechanism tags and touched files, projected from the
  `tool_calls` journal through `Harness.Intent.Record.from_tool_call/1` —
  the Intent-surface replay of the corpora). Purity is what makes the
  miner testable without a fire: the same corpora yield the same templates,
  every time, on every host.
  """

  alias Harness.Intent.Record

  # The materiality band (the second apply_edit draw's): a seeded arm materially slower than its
  # baseline's same-ticket median wall fails the draw — this slice's premise
  # is SPEED, so equal accuracy with slower wall is a refutation.
  @band 0.10

  @typedoc "One completed run as the corpora journal it: the miner's input."
  @type run :: %{
          required(:run_key) => String.t(),
          required(:check_kind) => :script | :suite,
          required(:resolved) => boolean(),
          required(:wall_ms) => non_neg_integer() | nil,
          required(:calls) => non_neg_integer(),
          required(:tokens) => non_neg_integer(),
          optional(:mechanisms) => %{String.t() => non_neg_integer()},
          optional(:files) => [String.t()]
        }

  @typedoc "One mined template: a goal-shape cluster's success pattern."
  @type template :: %{
          required(:key) => String.t(),
          required(:check) => String.t(),
          required(:files) => String.t(),
          required(:mechanisms) => %{String.t() => float()},
          required(:mechanism_calls) => non_neg_integer(),
          required(:envelope) => %{String.t() => [non_neg_integer()]},
          required(:runs) => pos_integer(),
          required(:provenance) => [String.t()],
          required(:version) => pos_integer()
        }

  @typedoc "One recorded A/B evidence row (a recorded draw, per ticket per arm)."
  @type evidence_row :: %{
          required(:draw) => String.t(),
          required(:ticket) => String.t(),
          required(:role) => :baseline | :seeded,
          required(:resolved) => boolean(),
          required(:wall_ms) => non_neg_integer() | nil,
          required(:template) => String.t() | nil
        }

  @doc "The materiality band, for tests and the report."
  @spec band() :: float()
  def band, do: @band

  # --- mining -----------------------------------------------------------------

  @doc """
  The kernel's proposal step, pure over its arguments: cluster the corpus's
  RESOLVED runs by goal shape — the ticket's check kind and the touched-file
  profile (the Intent surface's apply_edit subjects, classified) — and emit
  one template per cluster: the check profile, the typical edit/mechanism
  distribution (the apply_edit route's mechanism tags), the envelope
  quartiles, and the provenance run keys. Unresolved runs induce nothing.
  Order-independent: the templates come out sorted by key, and a re-run
  over the same corpora is identical.
  """
  @spec mine([run()], pos_integer()) :: [template()]
  def mine(runs, version \\ 1) when is_list(runs) and is_integer(version) and version > 0 do
    runs
    |> Enum.filter(& &1.resolved)
    |> Enum.sort_by(& &1.run_key)
    |> Enum.group_by(&goal_shape/1)
    |> Enum.map(fn {key, cluster} -> template(key, cluster, version) end)
    |> Enum.sort_by(& &1.key)
  end

  @doc """
  A run's goal-shape key: `<check kind>:<touched-file classes>`, e.g.
  `script:lib+migration`. The check kind is what a NEW mission declares
  (the seed-time match key); the file profile is what its resolved
  forerunners touched — the prior's shape.
  """
  @spec goal_shape(run()) :: String.t()
  def goal_shape(%{check_kind: kind} = r) when kind in [:script, :suite] do
    profile =
      r
      |> Map.get(:files, [])
      |> Enum.map(&file_class/1)
      |> Enum.uniq()
      |> Enum.sort()
      |> Enum.join("+")

    "#{kind}:#{if(profile == "", do: "none", else: profile)}"
  end

  @doc """
  The file class of one touched path — the coarse profile the clustering
  keys on (`migration`, `test`, `config`, `mission`, `lib`, `other`).
  Checked most specific first: a path carries several hints at once.
  """
  @spec file_class(String.t()) :: String.t()
  def file_class(path) when is_binary(path) do
    cond do
      String.contains?(path, "priv/repo/migrations") -> "migration"
      String.contains?(path, "/test/") or String.starts_with?(path, "test/") -> "test"
      String.contains?(path, "/config/") or String.starts_with?(path, "config/") -> "config"
      String.contains?(path, "/missions/") or String.starts_with?(path, "missions/") -> "mission"
      String.contains?(path, "/lib/") or String.starts_with?(path, "lib/") -> "lib"
      true -> "other"
    end
  end

  defp template(key, cluster, version) do
    [check_kind, profile] = String.split(key, ":", parts: 2)
    {mechanisms, calls} = mechanism_distribution(cluster)

    %{
      key: key,
      check: check_kind,
      files: profile,
      mechanisms: mechanisms,
      mechanism_calls: calls,
      envelope: %{
        "wall_ms" => quartiles(cluster, :wall_ms),
        "calls" => quartiles(cluster, :calls),
        "tokens" => quartiles(cluster, :tokens)
      },
      runs: length(cluster),
      provenance: Enum.map(cluster, & &1.run_key),
      version: version
    }
  end

  # The typical edit/mechanism distribution: proportions over the cluster's
  # EVERY apply_edit call — the decided tags (`text`, `symbol`, ...), plus
  # `rejected` (the route declined or the call errored). That denominator is
  # what keeps the templates comparable to the live router bands (text
  # 74-82%, symbol ~7% are shares of ALL calls). Proportions are rounded to
  # three decimals; `mechanism_calls` keeps the count they came from.
  defp mechanism_distribution(cluster) do
    counts =
      cluster
      |> Enum.flat_map(&(Map.get(&1, :mechanisms, %{}) |> Map.to_list()))
      |> Enum.map(fn {m, n} -> {to_string(m), n} end)
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Map.new(fn {m, ns} -> {m, Enum.sum(ns)} end)

    total = counts |> Map.values() |> Enum.sum()

    dist =
      if total == 0 do
        %{}
      else
        counts
        |> Enum.map(fn {m, n} -> {m, Float.round(n / total, 3)} end)
        |> Enum.sort_by(&elem(&1, 0))
        |> Map.new()
      end

    {dist, total}
  end

  @doc """
  The corpus-wide mechanism distribution the templates imply, weighted by
  each template's decided-call count — the sanity check: a mis-clustering
  miner distorts it away from the live router distribution (draw 5: text 74%,
  symbol 7%).
  """
  @spec aggregate_mechanisms([template()]) :: %{String.t() => float()}
  def aggregate_mechanisms(templates) when is_list(templates) do
    counts =
      templates
      |> Enum.flat_map(fn t ->
        Enum.map(t.mechanisms, fn {m, p} -> {m, p * t.mechanism_calls} end)
      end)
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Map.new(fn {m, ws} -> {m, Enum.sum(ws)} end)

    total = counts |> Map.values() |> Enum.sum()

    if total == 0 do
      %{}
    else
      counts |> Enum.map(fn {m, w} -> {m, Float.round(w / total, 3)} end) |> Map.new()
    end
  end

  # Quartiles, linear interpolation (position = q * (n-1) on the sorted
  # values), rounded to integers. Deterministic; empty axis → [0, 0, 0].
  defp quartiles(cluster, axis) do
    values =
      cluster
      |> Enum.map(&Map.get(&1, axis))
      |> Enum.reject(&is_nil/1)
      |> Enum.sort()

    case values do
      [] -> [0, 0, 0]
      values -> [q(values, 0.25), q(values, 0.5), q(values, 0.75)]
    end
  end

  defp q(values, frac) do
    n = length(values)
    pos = frac * (n - 1)
    lo = floor(pos) |> max(0)
    hi = ceil(pos) |> min(n - 1)
    a = Enum.at(values, lo) * 1.0
    b = Enum.at(values, hi) * 1.0

    round(a + (b - a) * (pos - lo))
  end

  # --- the seed-time match ------------------------------------------------------

  @doc """
  The template a NEW mission's declared shape matches: the largest resolved
  cluster of the same check kind — most runs wins, ties break on the
  lexicographically smaller key. nil when the set has no template for the
  kind. The match uses ONLY what the new mission declares before it runs
  (the check kind) — never anything the run has not done yet.
  """
  @spec match([template()], :script | :suite) :: template() | nil
  def match(templates, check_kind) when is_list(templates) and check_kind in [:script, :suite] do
    kind = to_string(check_kind)

    templates
    |> Enum.filter(&(&1.check == kind))
    |> Enum.sort_by(&{-&1.runs, &1.key})
    |> Enum.take(1)
    |> case do
      [t] -> t
      [] -> nil
    end
  end

  # --- the application path ------------------------------------------------------

  @doc """
  The application path, called where a bench run is seeded (`run_ticket`):
  one `success_pattern.seed` Intent-surface row for the run — mechanism =
  the matched template's goal-shape key, subject = the suggested envelope
  and expected mechanism distribution as compact JSON, kind `:observation`,
  run_id = the run's id (the join key). Nothing else: no prompt text, no
  meter write, no model call.

  `:disabled` unless the `:success_patterns` flag is on AND a person has
  recorded the template set (`:success_patterns_set` — the mined set, the
  draw's proposal); `{nil, nil}` when no template matches the declared
  shape; otherwise the emitted record and its template.
  """
  @spec seed_run(String.t(), :script | :suite) ::
          :disabled | {nil, nil} | {Record.t() | nil, template() | nil}
  def seed_run(run_id, check_kind) when is_binary(run_id) and check_kind in [:script, :suite] do
    enabled? = Application.get_env(:harness, :success_patterns, false)
    set = Application.get_env(:harness, :success_patterns_set)

    case {enabled?, set} do
      {true, %{version: v, templates: templates}} when is_integer(v) and is_list(templates) ->
        case match(templates, check_kind) do
          nil ->
            {nil, nil}

          t ->
            r = record(run_id, t)
            Record.emit(r)
            {r, t}
        end

      _ ->
        :disabled
    end
  end

  @doc "The seed row for a template, as the record builds it (not emitted)."
  @spec record(String.t(), template()) :: Record.t()
  def record(run_id, %{} = t) when is_binary(run_id) do
    Record.build(%{
      run_id: run_id,
      decision_point: "success_pattern.seed",
      mechanism: t.key,
      kind: "observation",
      subject: subject(t),
      outcome: "ok"
    })
  end

  @doc """
  The seed row's subject: the template's prior, compact JSON — the
  suggested envelope quartiles and the expected mechanism distribution.
  A prior, never a meter: nothing reads it to tune the run.
  """
  @spec subject(template()) :: String.t()
  def subject(%{} = t) do
    Jason.encode!(%{
      "envelope" => %{
        "wall_ms" => t.envelope["wall_ms"],
        "calls" => t.envelope["calls"],
        "tokens" => t.envelope["tokens"]
      },
      "mechanisms" => t.mechanisms
    })
  end

  # --- expiry -----------------------------------------------------------------

  @doc """
  The expiry check (the assurance ladder, rung two): a template expires when
  its recorded A/B was a small draw that a later, LARGER draw refutes — the
  seeded arm materially slower or worse than the same draw's baseline arm.
  The rows are recorded draws (the fire TSVs, projected); `templates` is the
  currently recorded set. The recorded draws carry no timestamps, so the
  ladder ranks like S3's: the acceptance draw is the smallest seeded draw
  (ties break on the draw name), and only draws with STRICTLY more seeded
  tickets can overturn it.

  Per comparison draw (strictly more tickets than the acceptance draw):

    * a regression is a ticket the baseline resolves and the seeded arm does
      not; a win is the flip;
    * the speed check: over tickets both arms resolve, the seeded median
      wall above the baseline's by more than the materiality band fails the
      draw (equal accuracy with slower wall FAILS — the premise is speed);
    * the draw fails when regressions outnumber wins or the speed check
      fails; every template that seeded a ticket of that draw WITHOUT a
      per-ticket win expires (a template absent from the draw has no
      evidence either way and is retained).

  Pure: the replay script runs it; nothing expires in the background.
  """
  @spec expire([evidence_row()], [template()]) :: %{
          expired: [%{key: String.t(), reason: String.t()}],
          retained: [String.t()],
          draws: [
            %{
              draw: String.t(),
              tickets: pos_integer(),
              regressions: non_neg_integer(),
              wins: non_neg_integer(),
              seeded_wall: non_neg_integer() | nil,
              baseline_wall: non_neg_integer() | nil,
              speed_fail?: boolean(),
              fails?: boolean()
            }
          ]
        }
  def expire(rows, templates) when is_list(rows) and is_list(templates) do
    accepted = Enum.map(templates, & &1.key)
    seeded = Enum.filter(rows, &(&1.role == :seeded or &1.role == "seeded"))
    baseline = Enum.filter(rows, &(&1.role == :baseline or &1.role == "baseline"))

    draws =
      seeded
      |> Enum.group_by(& &1.draw)
      |> Map.new(fn {draw, rs} -> {draw, Enum.sort_by(rs, & &1.ticket)} end)

    baselines =
      baseline
      |> Enum.group_by(& &1.draw)
      |> Map.new(fn {draw, rs} -> {draw, Map.new(rs, &{&1.ticket, &1})} end)

    ranked =
      draws
      |> Enum.map(fn {draw, rs} -> %{draw: draw, rows: rs} end)
      |> Enum.sort_by(&{length(&1.rows), &1.draw})

    case ranked do
      [] ->
        %{expired: [], retained: accepted, draws: []}

      [acceptance | later] ->
        comparisons =
          for comparison <- later, length(comparison.rows) > length(acceptance.rows) do
            compare(comparison, Map.get(baselines, comparison.draw, %{}))
          end

        expired =
          for comparison <- comparisons,
              comparison.fails?,
              %{key: key, reason: reason} <- expired_templates(comparison, accepted) do
            %{key: key, reason: reason}
          end
          |> Enum.uniq_by(& &1.key)

        expired_keys = Enum.map(expired, & &1.key)

        %{
          expired: expired,
          retained: Enum.reject(accepted, &(&1 in expired_keys)),
          draws: [acceptance_summary(acceptance) | Enum.map(comparisons, &summary(&1))]
        }
    end
  end

  defp compare(%{draw: draw, rows: seeded_rows}, baselines) do
    pairs =
      for row <- seeded_rows, base = Map.get(baselines, row.ticket) do
        {row, base}
      end

    regressions =
      Enum.count(pairs, fn {s, b} -> truthy(b.resolved) and not truthy(s.resolved) end)

    wins = Enum.count(pairs, fn {s, b} -> truthy(s.resolved) and not truthy(b.resolved) end)

    {seeded_wall, baseline_wall, speed_fail?} = speed(pairs)

    %{
      draw: draw,
      tickets: length(seeded_rows),
      regressions: regressions,
      wins: wins,
      seeded_wall: seeded_wall,
      baseline_wall: baseline_wall,
      speed_fail?: speed_fail?,
      fails?: regressions > wins or speed_fail?,
      pairs: pairs
    }
  end

  # The reported summary of one comparison (the paired rows are internal).
  defp summary(comparison), do: Map.drop(comparison, [:pairs])

  # The premise is SPEED: over the tickets both arms resolve, the seeded
  # median wall above the baseline's by more than the band fails the draw.
  defp speed(pairs) do
    {seeded, baseline} =
      pairs
      |> Enum.filter(fn {s, b} -> truthy(s.resolved) and truthy(b.resolved) end)
      |> Enum.map(fn {s, b} -> {s.wall_ms, b.wall_ms} end)
      |> Enum.filter(fn {s, b} -> is_integer(s) and is_integer(b) end)
      |> Enum.unzip()

    case seeded do
      [] ->
        {nil, nil, false}

      _ ->
        s = median(seeded)
        b = median(baseline)
        {s, b, s > b * (1 + @band)}
    end
  end

  # A failed draw expires every template that seeded one of the draw's
  # tickets without a per-ticket win on it. A win is the resolution flip:
  # the seeded arm resolves what the baseline did not. A template absent
  # from the draw has no evidence either way and stays.
  defp expired_templates(comparison, accepted) do
    comparison.pairs
    |> Enum.filter(fn {s, _b} -> is_binary(s.template) and s.template in accepted end)
    |> Enum.group_by(fn {s, _b} -> s.template end)
    |> Enum.flat_map(fn {key, pairs} ->
      won? = Enum.any?(pairs, fn {s, b} -> truthy(s.resolved) and not truthy(b.resolved) end)

      if won? do
        []
      else
        [
          %{
            key: key,
            reason:
              "draw #{comparison.draw} (n=#{comparison.tickets}): " <>
                "#{comparison.regressions} regression(s) > #{comparison.wins} win(s)" <>
                speed_reason(comparison)
          }
        ]
      end
    end)
  end

  defp speed_reason(%{speed_fail?: true, seeded_wall: s, baseline_wall: b}),
    do: "; seeded median wall #{s} ms > #{b} ms +#{round(@band * 100)}% band"

  defp speed_reason(_), do: ""

  defp acceptance_summary(%{draw: draw, rows: rows}) do
    %{
      draw: draw,
      tickets: length(rows),
      regressions: 0,
      wins: 0,
      seeded_wall: nil,
      baseline_wall: nil,
      speed_fail?: false,
      fails?: false
    }
  end

  # --- helpers ----------------------------------------------------------------

  defp truthy(true), do: true
  defp truthy(false), do: false
  defp truthy("true"), do: true
  defp truthy(_), do: false

  defp median(values) do
    sorted = Enum.sort(values)
    n = length(sorted)

    if rem(n, 2) == 1 do
      Enum.at(sorted, div(n, 2))
    else
      div(Enum.at(sorted, div(n, 2) - 1) + Enum.at(sorted, div(n, 2)), 2)
    end
  end
end
