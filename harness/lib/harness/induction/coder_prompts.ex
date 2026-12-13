defmodule Harness.Induction.CoderPrompts do
  @moduledoc """
  The coder-prompt IR: induce which instruction clauses the
  coder prompts carry.

  The premise is not steering — the steering draws showed hand-written steering is
  ignored or noise — it is EARNED prompt content: clauses are proposed from
  the bench's recorded failure history, accepted only when an A/B bench draw
  shows they earn their place, and recorded as Intent-surface rows (S1's
  join key) so the acceptance is itself measured. Doctrine: the kernel
  proposes (`induce/2`, the Space); declarations decide (the bench, then a
  person recording the adoption).

  A clause is a one-sentence, checkable instruction over something the run
  can verify (its own reads, tests, edits, the ticket's wording) — never a
  tone, a persona, or a fact about the world. Each clause declares the
  failure signature that induces it (`induced_by`: the bench's
  `error_code` vocabulary); the same failure record shape the
  failure-cluster IR reads. `induce/2` is the kernel's whole proposal step:
  pure over its arguments, deduped against the current instructions, every
  clause carrying its provenance (which failures induced it) and a version.

  The application path is proposal-only: `adorn/1` appends accepted clauses
  to the coder instructions as a fenced `<!-- induced:N -->` block after the
  edit-guidance paragraph, and nothing writes to instructions without a
  person-configured accepted set and the `:coder_clauses` flag (default
  OFF — the ship decision is the A/B verdict's). Expiry is a
  check, not a process: `expire/2` reads recorded draws and names the
  clauses a later, larger draw fails; the replay script runs it and the
  next seed rotation drops the block.
  """

  @behaviour Harness.Induction.IR

  alias Harness.Induction.IR
  alias Harness.Induction.CoderPrompts.{Scorer, Space}
  alias Harness.Induction.CoderPrompts.Proposers.FromFailures
  alias Harness.Intent.Record

  # The clause vocabulary: one sentence each, checkable, each with the
  # failure signature that induces it (the bench runs' recorded
  # `error_code`s — the recorded failure history over the bench
  # corpora). Declared order is the block's rendering
  # order. A signature matches when the failure record's `error_code` is
  # in the clause's `induced_by`; records with no binary error_code induce
  # nothing. Extending the vocabulary means adding an entry here with a
  # signature over the recorded failure fields — never editing a shipped
  # clause's text (published versions are immutable once rotated).
  @clauses [
    %{
      id: "act_on_evidence",
      text:
        "Stop reading and act: once the evidence names the fix, make the edit instead of reading further.",
      induced_by: ["no_progress_reading"]
    },
    %{
      id: "check_ticket_wording",
      text:
        "Before your final answer, check your work against each requirement in the ticket's own words.",
      induced_by: ["criteria_not_met"]
    },
    %{
      id: "vary_the_approach",
      text:
        "If a test still fails after your fix, change the approach instead of running it unchanged.",
      induced_by: ["rerun_failing"]
    },
    %{
      id: "answer_shape",
      text:
        "Give your final answer as plain text that names what you changed and how you verified it.",
      induced_by: ["output_uncastable", "invalid"]
    },
    %{
      id: "smallest_fix_then_test",
      text:
        "Make the smallest change that could fix the failure, then test it before reading anything else.",
      induced_by: ["deadline_passed", "deadline_exceeded"]
    }
  ]

  # The edit-guidance paragraph's last sentence in `Harness.Dev.Seeds.instructions/0`:
  # the fenced block is appended immediately after that paragraph.
  @edit_guidance_end "do not re-read the file to confirm an edit."

  @typedoc "A clause as the vocabulary declares it, with the inducing version stamped."
  @type entry :: %{
          required(:id) => String.t(),
          required(:text) => String.t(),
          required(:induced_by) => [String.t()],
          optional(:version) => pos_integer()
        }

  @typedoc "One recorded failure: the fields the bench journals carry per run."
  @type failure :: %{
          required(:key) => String.t(),
          optional(:error_code) => String.t() | nil
        }

  @typedoc "One A/B evidence row: one ticket, one arm, one draw."
  @type evidence_row :: %{
          required(:clauses) => [String.t()],
          required(:case) => String.t(),
          required(:resolved) => boolean(),
          required(:draw) => String.t()
        }

  @impl true
  def name, do: :coder_prompts

  @impl true
  def space, do: Space

  @impl true
  def proposers, do: [FromFailures]

  @impl true
  def scorer, do: Scorer

  @impl true
  def search_opts,
    do: [max_generations: 1, early_stop_rounds: 0, per_case_elitism?: false, top_k_total: 7]

  @impl true
  def actual(case), do: [case.expected]

  @impl true
  def normalise(outcome), do: [outcome]

  @impl true
  def describe(c), do: %{"clauses" => c.clauses}

  @impl true
  def context(_optimise_cases, opts) do
    failures = Keyword.fetch!(opts, :failures)

    %{
      clauses: induce(failures, Keyword.get(opts, :instructions, "")),
      outcomes: Keyword.get(opts, :outcomes, %{})
    }
  end

  @doc "The clause vocabulary, in the order the block renders them."
  @spec clauses() :: [entry()]
  def clauses, do: Enum.map(@clauses, &Map.put(&1, :version, nil))

  @doc "Every non-empty subset of `ids`, in the given order."
  @spec subsets([String.t()]) :: [[String.t()]]
  def subsets([]), do: []

  def subsets(ids) when is_list(ids) do
    for bits <- 1..(2 ** length(ids) - 1) do
      ids
      |> Enum.with_index()
      |> Enum.filter(fn {_id, index} -> Bitwise.band(bits, Bitwise.bsl(1, index)) != 0 end)
      |> Enum.map(&elem(&1, 0))
    end
  end

  @doc """
  The kernel's proposal step, pure over its arguments: the clauses the
  failure history induces, in vocabulary order, each with its provenance
  (`induced_from` — the failure keys whose signature matched) and the
  version stamped. A clause whose normalized text already appears in
  `instructions` is deduped out; nothing proposes twice.
  """
  @spec induce([failure()], String.t(), pos_integer()) :: [entry()]
  def induce(failures, instructions, version \\ 1)
      when is_list(failures) and is_binary(instructions) and is_integer(version) and version > 0 do
    for entry <- clauses(),
        provenance = induced_from(entry, failures),
        provenance != [],
        not redundant?(entry.text, instructions) do
      entry
      |> Map.put(:version, version)
      |> Map.put(:induced_from, provenance)
    end
  end

  @doc """
  The application path, called where the coder instructions are assembled
  (the seed rotation). Appends the configured accepted clause set as a
  fenced block — but only when a person has recorded the adoption (config
  `:coder_clauses_set`) AND the `:coder_clauses` flag is on. Anything else
  returns the instructions byte-identical: nothing enters the prompt
  without a passed A/B and a recorded acceptance.
  """
  @spec adorn(String.t()) :: {String.t(), [entry()]}
  def adorn(base) when is_binary(base) do
    set = Application.get_env(:harness, :coder_clauses_set)
    enabled? = Application.get_env(:harness, :coder_clauses, false)

    case {enabled?, set} do
      {true, %{clauses: ids, version: version}} when is_list(ids) and is_integer(version) ->
        entries = accepted_entries(ids, version)
        {apply_block(base, entries, version), entries}

      _ ->
        {base, []}
    end
  end

  @doc """
  Renders and appends the fenced `<!-- induced:N -->` block after the
  edit-guidance paragraph. Raises when the instructions already carry a
  block (never two), when the anchor paragraph is missing (the
  instructions changed; the insertion point must be revisited), or when an
  entry is not a declared clause.
  """
  @spec apply_block(String.t(), [entry()], pos_integer()) :: String.t()
  def apply_block(instructions, entries, version)
      when is_binary(instructions) and is_integer(version) and version > 0 do
    entries = validated(entries)
    block = render_block(entries, version)

    if Regex.match?(~r/<!-- induced:\d+ -->/, instructions) do
      raise ArgumentError, "the instructions already carry an induced block"
    end

    case :binary.split(instructions, @edit_guidance_end) do
      [_] ->
        raise ArgumentError,
              "missing edit-guidance anchor #{inspect(@edit_guidance_end)} — revisit the insertion point"

      [before, rest] ->
        {line_rest, rest} = line_rest(rest)
        before <> @edit_guidance_end <> line_rest <> "\n" <> block <> "\n\n" <> rest
    end
  end

  @doc """
  Removes the induced block. No block present → the instructions unchanged
  (idempotent: an expired clause's removal runs on every rotation).
  """
  @spec remove_block(String.t()) :: String.t()
  def remove_block(instructions) when is_binary(instructions) do
    Regex.replace(
      ~r/\n\n<!-- induced:\d+ -->\n.*?<!-- \/induced:\d+ -->\n\n/s,
      instructions,
      "\n",
      global: false
    )
  end

  @doc "The applied block's version, or nil when no block is present."
  @spec block_version(String.t()) :: pos_integer() | nil
  def block_version(instructions) when is_binary(instructions) do
    case Regex.run(~r/<!-- induced:(\d+) -->/, instructions) do
      [_, version] -> String.to_integer(version)
      nil -> nil
    end
  end

  @doc """
  The entries the applied block carries, resolved against the declared
  vocabulary. Raises when a block line is not a declared clause's text —
  the prompt carries declared clauses only.
  """
  @spec block_entries(String.t()) :: [entry()]
  def block_entries(instructions) when is_binary(instructions) do
    case Regex.run(~r/<!-- induced:\d+ -->\n(.*?)<!-- \/induced:\d+ -->/s, instructions) do
      [_, body] ->
        by_text = Map.new(clauses(), fn entry -> {entry.text, entry} end)

        body
        |> String.split("\n", trim: true)
        |> Enum.map(fn line ->
          case line do
            "- " <> text ->
              case Map.fetch(by_text, text) do
                {:ok, entry} ->
                  entry

                :error ->
                  raise ArgumentError,
                        "induced block line is not a declared clause: #{inspect(line)}"
              end

            other ->
              raise ArgumentError,
                    "induced block line is not a declared clause: #{inspect(other)}"
          end
        end)

      nil ->
        []
    end
  end

  @doc """
  The clause application as an Intent-surface row per clause
  (`decision_point` `coder_prompt.clause`, mechanism = the clause id, kind
  `:effect`, subject = the version key, run_id = the published version's
  id — the durable unit the decision governs). One row per applied clause,
  so the standing ratio sees prompt-level decisions alongside the rest of
  the surface. Best-effort, like every writer.
  """
  @spec record_application(String.t(), String.t(), [entry()]) :: [Record.t()]
  def record_application(version_id, version_key, entries)
      when is_binary(version_id) and is_binary(version_key) and is_list(entries) do
    records =
      for entry <- validated(entries) do
        Record.build(%{
          run_id: version_id,
          decision_point: "coder_prompt.clause",
          mechanism: entry.id,
          kind: "effect",
          subject: version_key,
          outcome: "ok"
        })
      end

    Enum.each(records, &Record.emit/1)
    records
  end

  @doc """
  The expiry check (assurance ladder, rung two): a clause expires when its
  recorded A/B was a small draw that a later, LARGER draw fails. The rows
  are recorded draws (`Evidence.read/1`); `entries` is the currently
  applied block. The acceptance draw is the smallest draw carrying the
  accepted clause set; a later draw with more cases fails the set when its
  paired per-ticket result is strictly worse than the same draw's baseline
  arm (clauses `[]`): more regressions (baseline resolved, set unresolved)
  than wins. A failed draw expires every clause of the set with no
  per-ticket win in it. Pure: the replay/ratio script runs it; nothing
  expires in the background.
  """
  @spec expire([evidence_row()], [entry()]) :: %{
          expired: [%{id: String.t(), reason: String.t()}],
          retained: [String.t()],
          draws: [
            %{
              draw: String.t(),
              cases: pos_integer(),
              regressions: non_neg_integer(),
              wins: non_neg_integer(),
              fails?: boolean()
            }
          ]
        }
  def expire(rows, entries) when is_list(rows) and is_list(entries) do
    accepted = entries |> validated() |> Enum.map(& &1.id)
    set_rows = Enum.filter(rows, &match?(%{clauses: ^accepted}, &1))
    baseline_rows = Enum.filter(rows, &match?(%{clauses: []}, &1))

    draws =
      set_rows
      |> Enum.group_by(& &1.draw)
      |> Map.new(fn {draw, rs} -> {draw, Map.new(rs, &{&1.case, &1.resolved})} end)

    baselines =
      baseline_rows
      |> Enum.group_by(& &1.draw)
      |> Map.new(fn {draw, rs} -> {draw, Map.new(rs, &{&1.case, &1.resolved})} end)

    ranked =
      draws
      |> Enum.map(fn {draw, cases} -> %{draw: draw, cases: Map.new(cases)} end)
      |> Enum.sort_by(&{map_size(&1.cases), &1.draw})

    case ranked do
      [] ->
        %{expired: [], retained: accepted, draws: []}

      [acceptance | later] ->
        # The letter of the ladder: only draws with strictly more cases can
        # overturn the acceptance draw.
        comparisons =
          for comparison <- later,
              map_size(comparison.cases) > map_size(acceptance.cases) do
            base = Map.get(baselines, comparison.draw, %{})

            frequencies =
              Map.merge(comparison.cases, base, fn _case, set_r, base_r ->
                cond do
                  base_r == true and set_r == false -> :regression
                  base_r == false and set_r == true -> :win
                  true -> :tie
                end
              end)
              |> Map.values()
              |> Enum.frequencies()

            regressions = Map.get(frequencies, :regression, 0)
            wins = Map.get(frequencies, :win, 0)

            %{
              draw: comparison.draw,
              cases: map_size(comparison.cases),
              regressions: regressions,
              wins: wins,
              fails?: regressions > wins
            }
          end

        expired =
          for comparison <- comparisons, comparison.fails? != false, into: [] do
            reason =
              "draw #{comparison.draw} (n=#{comparison.cases}): " <>
                "#{comparison.regressions} regression(s) > #{comparison.wins} win(s)"

            Enum.map(accepted, &%{id: &1, reason: reason})
          end
          |> List.flatten()
          |> Enum.uniq_by(& &1.id)

        expired_ids = Enum.map(expired, & &1.id)

        %{
          expired: expired,
          retained: Enum.reject(accepted, &(&1 in expired_ids)),
          draws: [acceptance_summary(acceptance) | comparisons]
        }
    end
  end

  defp acceptance_summary(%{draw: draw, cases: cases}),
    do: %{draw: draw, cases: map_size(cases), regressions: 0, wins: 0, fails?: false}

  # -- the A/B evidence file --------------------------------------------------

  @doc """
  Run the coder-prompt IR over recorded A/B evidence. `opts[:failures]`
  (the inducing history) and `opts[:outcomes]` (`Evidence.table/1`'s
  `%{{clauses, case} => outcome}`) are the evidence; `opts[:instructions]`
  dedupes the proposal.
  """
  @spec propose([map()], keyword()) :: {:ok, map()} | {:error, term()}
  def propose(cases, opts \\ [])

  def propose(cases, opts) when is_list(opts) do
    if Keyword.has_key?(opts, :failures) do
      IR.propose(__MODULE__, cases, opts)
    else
      {:error, :missing_failures}
    end
  end

  # -- helpers ----------------------------------------------------------------

  defp induced_from(entry, failures) do
    for %{key: key, error_code: code} <- failures,
        is_binary(code),
        code in entry.induced_by do
      key
    end
    |> Enum.uniq()
  end

  # A clause is redundant when its normalized text already appears in the
  # instructions: lowercase, punctuation stripped, whitespace collapsed.
  defp redundant?(text, instructions) do
    String.contains?(normalize(instructions), normalize(text))
  end

  defp normalize(text) do
    text
    |> String.downcase()
    |> String.replace(~r/[^\w\s]/, " ")
    |> String.split()
    |> Enum.join(" ")
  end

  defp validated(entries) do
    declared = Map.new(clauses(), fn entry -> {entry.id, entry} end)

    Enum.map(entries, fn entry ->
      id = Map.fetch!(entry, :id)

      declared_entry =
        case Map.fetch(declared, id) do
          {:ok, declared_entry} ->
            declared_entry

          :error ->
            raise ArgumentError,
                  "unknown clause #{inspect(id)}: the block carries declared clauses only"
        end

      version = Map.get(entry, :version) || Map.get(declared_entry, :version)

      %{
        id: id,
        text: Map.get(entry, :text, declared_entry.text),
        induced_by: declared_entry.induced_by,
        version: version
      }
      |> tap(fn normalized ->
        unless is_binary(normalized.text) and normalized.text == declared_entry.text do
          raise ArgumentError,
                "clause #{inspect(id)}'s text is not the declared wording"
        end
      end)
    end)
  end

  defp accepted_entries(ids, version) do
    declared = Map.new(clauses(), fn entry -> {entry.id, entry} end)

    Enum.map(ids, fn id ->
      case Map.fetch(declared, id) do
        {:ok, entry} ->
          %{entry | version: version}

        :error ->
          raise ArgumentError, "unknown accepted clause #{inspect(id)} in :coder_clauses_set"
      end
    end)
  end

  defp render_block(entries, version) do
    lines = Enum.map(entries, &("- " <> &1.text))

    Enum.join(["<!-- induced:#{version} -->" | lines] ++ ["<!-- /induced:#{version} -->"], "\n")
  end

  # The remainder of the anchor's own line (through its newline), so the
  # block starts on a fresh line even when the anchor sits mid-line.
  defp line_rest(rest) do
    case :binary.split(rest, "\n") do
      [line, more] -> {line <> "\n", more}
      [line] -> {line, ""}
    end
  end
end
