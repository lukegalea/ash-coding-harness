defmodule Harness.Intent.Observation do
  @moduledoc """
  The observation compiler: referent extractors over
  the run's DECLARED inputs — the ticket text, the mission goal and the
  worktree file index — and nothing else. A referent the declared inputs
  name compiles to exactly one kit query or is `:uncompilable` with a
  reason; it is never guessed.

  The compiler is PURE: the same declared inputs yield the same referents
  and the same compilation, every time, on every host. Purity is what makes
  the journal-replay measurement exact — a replay recomputes what the
  compiler WOULD have compiled from the inputs the run declared, so the S2
  evidence bar (`scripts/observation-intent.sh`) needs no fire.

  The proposal path (`propose/1`, called from the pre-model seam
  `Harness.AgentRuntime.prepare_messages/2`) executes each compiled query
  through the kit's own code path (`Harness.Tools.Kit.execute/3`) and
  proposes the answers as capped provenance-stamped notes — the EditPolicy
  note convention (an appended `<steering>` user message, logged, counted).
  Proposals are NEVER enforced: the tools stay, the model decides, and the
  stale-digest guards remain the only hard gates. The plane adds no
  model-facing behavior beyond the note and makes no model call.

  Every referent — compiled or not — writes one `observation.compile` row
  through `Harness.Intent.Record` (kind `:observation`, the compiled kit
  query as the mechanism, the vocabulary version as the record's
  `compiler_version`), so the same one-line surface the rest of the intent
  plane writes carries the compiler's decisions.
  """

  alias Harness.Intent.Record
  alias Harness.Tools.Kit

  @version "obs_v2"

  # The note's caps: at most this many answers, at most this many characters
  # of any one answer, at most this many characters in the whole note. The
  # note rides one model call at most; it never becomes the conversation.
  @max_note_answers 3
  @max_answer_chars 800
  @max_note_chars 2400

  # A path-like token: word characters, dots, slashes and dashes, ending in
  # an extension (`note.ex`, `harness/lib/harness/note.ex`, `README.md`).
  @path_token ~r/[A-Za-z0-9_][A-Za-z0-9_\-\.\/]*\.[A-Za-z][A-Za-z0-9]*/

  # A module reference: capitalized, dot-separated segments
  # (`Harness.Note`, `Harness.Daemons.Pool`, `AshAgent.Loop`). obs_v2 adds
  # this vocabulary after the ds95/ds100 replay showed the corpora's
  # tickets name their referents as modules, not paths — and Elixir's own
  # file-naming convention, applied to the DECLARED index, resolves the
  # last segment deterministically (unique candidate compiles; zero or
  # several is uncompilable, never guessed).
  @module_token ~r/[A-Z][A-Za-z0-9_]*(?:\.[A-Z][A-Za-z0-9_]*)+/

  # The same vocabulary, anchored: a token is a module referent only when it
  # is ENTIRELY a dotted capitalized name (a path like lib/Foo/Bar.ex also
  # contains a module-shaped substring; the path vocabulary owns it).
  @module_token_exact ~r/\A[A-Z][A-Za-z0-9_]*(?:\.[A-Z][A-Za-z0-9_]*)+\z/

  @type declared :: %{
          optional(:ticket) => String.t() | nil,
          optional(:goal) => String.t() | nil,
          optional(:files) => [String.t()]
        }

  @type referent :: %{token: String.t(), source: :ticket | :goal, kind: :path | :module}
  @type compiled :: %{
          token: String.t(),
          source: :ticket | :goal,
          path: String.t(),
          query: {String.t(), map()}
        }
  @type uncompilable :: %{token: String.t(), source: :ticket | :goal, reason: String.t()}

  @doc "The compiler's vocabulary version; bumped on any vocabulary or rule change."
  @spec version() :: String.t()
  def version, do: @version

  @doc "The note's caps, for tests and the report."
  @spec caps() :: %{
          answers: pos_integer(),
          answer_chars: pos_integer(),
          note_chars: pos_integer()
        }
  def caps,
    do: %{
      answers: @max_note_answers,
      answer_chars: @max_answer_chars,
      note_chars: @max_note_chars
    }

  @doc """
  Pure: the referent tokens the declared inputs name, each with the input
  that named it and its vocabulary kind. Deterministic order (sorted,
  deduplicated per source).
  """
  @spec extract(declared()) :: [referent()]
  def extract(%{} = declared) do
    for {text, source} <- [
          {declared_input(declared, :ticket), :ticket},
          {declared_input(declared, :goal), :goal}
        ],
        is_binary(text),
        referent <- referents(text, source) do
      referent
    end
    |> Enum.uniq_by(&{&1.token, &1.source})
    |> Enum.sort_by(&{&1.token, &1.source})
  end

  def extract(_), do: []

  # A dotted capitalized name matches BOTH regexes (it has a dot before the
  # extension position and capitalized segments): it is a module reference,
  # and the module vocabulary owns it.
  defp referents(text, source) do
    modules = Regex.scan(@module_token, text, capture: :first) |> List.flatten()

    paths =
      text
      |> then(&Regex.scan(@path_token, &1, capture: :first))
      |> List.flatten()
      |> Enum.reject(&module_token?/1)

    Enum.map(modules, &%{token: &1, source: source, kind: :module}) ++
      Enum.map(paths, &%{token: &1, source: source, kind: :path})
  end

  defp module_token?(token), do: Regex.match?(@module_token_exact, token)

  @doc """
  Pure: compiles every referent to exactly one kit query, or marks it
  uncompilable with a reason. A token resolves when it names one declared
  file exactly — verbatim in the index, or as the unambiguous suffix of
  exactly one index entry. Absence and ambiguity are uncompilable; nothing
  is guessed.
  """
  @spec compile(declared()) :: %{compiled: [compiled()], uncompilable: [uncompilable()]}
  def compile(%{} = declared) do
    files = declared_input(declared, :files) || []
    index = MapSet.new(files)

    Enum.reduce(extract(declared), %{compiled: [], uncompilable: []}, fn referent, acc ->
      resolved =
        case referent.kind do
          :module -> resolve_module(referent.token, files)
          :path -> resolve_path(referent.token, index, files)
        end

      case resolved do
        {:ok, path} ->
          query = {"read", %{"path" => path}}
          compiled = %{token: referent.token, source: referent.source, path: path, query: query}
          %{acc | compiled: acc.compiled ++ [compiled]}

        {:error, reason} ->
          uncompilable = %{token: referent.token, source: referent.source, reason: reason}
          %{acc | uncompilable: acc.uncompilable ++ [uncompilable]}
      end
    end)
  end

  def compile(_), do: %{compiled: [], uncompilable: []}

  @doc "The compiled kit query's canonical string (the record's `mechanism`)."
  @spec query_string({String.t(), map()}) :: String.t()
  def query_string({"read", %{"path" => path}}) when is_binary(path), do: "read path=#{path}"

  def query_string({tool, %{} = args}) when is_binary(tool),
    do: "#{tool} " <> (args |> Enum.sort() |> Enum.map_join(" ", fn {k, v} -> "#{k}=#{v}" end))

  @doc """
  Pure: the capped provenance-stamped note for the executed answers (the
  kit's own read results, in compilation order). `nil` when nothing to
  propose — an all-uncompilable compile proposes nothing.
  """
  @spec note([map()]) :: String.t() | nil
  def note(answers) when is_list(answers) do
    capped = Enum.take(answers, @max_note_answers)

    if capped == [] do
      nil
    else
      header =
        "[observation intent #{@version}] the run's declared inputs name these files; their reads " <>
          "were run through the kit and the answers are proposed below — a proposal, never " <>
          "enforced: the tools are unchanged"

      body =
        capped
        |> Enum.map(&answer_line/1)
        |> Enum.join("\n")
        |> String.slice(0, @max_note_chars)

      header <> "\n" <> body
    end
  end

  def note(_), do: nil

  # One answer's provenance-stamped line: the kit query, the referent that
  # compiled to it, which declared input named it, the kit's own content
  # digest (so a stale answer is detectable) and the capped content itself.
  defp answer_line(%{query: query, token: token, source: source} = answer) do
    content =
      answer[:content] |> to_string() |> String.slice(0, @max_answer_chars)

    total = answer[:total_lines]
    digest = (answer[:digest] && "kit digest #{answer[:digest]}, ") || ""

    "- #{query_string(query)} — referent \"#{token}\" (#{source}), #{digest}" <>
      "#{lines_clause(total)}:" <>
      if(content == "", do: " <empty>", else: "\n  " <> String.replace(content, "\n", "\n  "))
  end

  defp lines_clause(nil), do: "content"
  defp lines_clause(total) when is_integer(total), do: "#{total} lines"

  # --- resolution -----------------------------------------------------------

  # A path referent resolves when it names one declared file exactly —
  # verbatim in the index, or as the unambiguous suffix of exactly one index
  # entry. Absence and ambiguity are uncompilable; nothing is guessed.
  defp resolve_path(token, index, files) do
    cond do
      MapSet.member?(index, token) ->
        {:ok, token}

      true ->
        case Enum.filter(files, &suffix?(&1, token)) do
          [path] -> {:ok, path}
          [] -> {:error, "not in the declared file index"}
          matches -> {:error, "#{length(matches)} declared files end in \"#{token}\""}
        end
    end
  end

  # A module referent resolves through Elixir's own file-naming convention,
  # applied to the declared index: the last segment, snake-cased, is the
  # file stem; exactly one declared `.ex`/`.exs` file carries it, or the
  # referent is uncompilable.
  defp resolve_module(token, files) do
    stem = token |> String.split(".") |> List.last() |> Macro.underscore()
    matches = Enum.filter(files, &file_stem?(&1, stem))

    case matches do
      [path] ->
        {:ok, path}

      [] ->
        {:error, "no declared file matches the module name's file convention (#{stem}.ex[.s])"}

      files ->
        {:error,
         "#{length(files)} declared files match the module name's file convention (#{stem}.ex[.s])"}
    end
  end

  defp file_stem?(file, stem) do
    base = Path.basename(file)
    Path.rootname(base) == stem and Path.extname(base) in [".ex", ".exs"]
  end

  defp suffix?(file, token), do: file == token or String.ends_with?(file, "/" <> token)

  # Reads a declared input under either key convention (the mission spec is
  # a term with atom keys; the replay's fixtures arrive string-keyed).
  defp declared_input(declared, key) do
    Map.get(declared, key) || Map.get(declared, Atom.to_string(key))
  end

  # --- the proposal path (impure, the seam's side) --------------------------

  @doc """
  The seam's proposal: gather the run's declared inputs, compile, execute
  the compiled queries through the kit, and return the capped note text.
  Writes one `observation.compile` record per referent (best-effort, like
  every intent writer) and makes no model call. `:none` when the plane has
  nothing to say: no mission, no spec, no workspace, or no referents
  compiled — never a guess and never an error that would disturb the run.
  """
  @spec propose(term()) :: {:ok, String.t()} | :none
  def propose(run) do
    with {:ok, declared, root} <- declared_inputs(run),
         %{compiled: compiled, uncompilable: uncompilable} <- compile(declared) do
      run_id = run && (Map.get(run, :id) || Map.get(run, "id"))
      emit_records(run_id, compiled, uncompilable)

      answers =
        compiled
        |> Enum.map(&execute(root, &1))
        |> Enum.filter(&match?({:ok, _}, &1))
        |> Enum.map(fn {:ok, answer} -> answer end)

      case note(answers) do
        nil -> :none
        note -> {:ok, note}
      end
    else
      _ -> :none
    end
  end

  # The kit's own code path: `Harness.Tools.Kit.execute/3`, exactly what a
  # model-issued read call dispatches through. The answer is the kit's own
  # result shape (numbered content, kit digest), capped at note time. A
  # failed read proposes nothing for that referent — the note never
  # fabricates; the compile record (already emitted) stands.
  defp execute(root, compiled) do
    {tool, args} = compiled.query

    case Kit.execute(root, tool, args) do
      {:ok, result} ->
        {:ok,
         compiled
         |> Map.put(:content, result[:content] || "")
         |> Map.put(:total_lines, result[:total_lines])
         |> Map.put(:digest, result[:digest])}

      _error ->
        :error
    end
  end

  defp emit_records(run_id, compiled, uncompilable) do
    for %{path: path, query: query} <- compiled do
      record(run_id, query_string(query), path, "ok")
    end

    for %{token: token} <- uncompilable do
      record(run_id, nil, token, "error")
    end

    :ok
  end

  defp record(run_id, mechanism, subject, outcome) do
    Record.build(%{
      run_id: run_id,
      decision_point: "observation.compile",
      mechanism: mechanism,
      kind: "observation",
      subject: subject,
      outcome: outcome,
      compiler_version: @version
    })
    |> Record.emit()
  end

  # The run's DECLARED inputs only: the run's input (the ticket text the run
  # was started with — for a mission run, the catalogue item's prompt), the
  # mission's catalogue goal, and the workspace worktree's file index
  # (`WorkspaceOps.list_files/2`, the harness's one file-index convention).
  # A run with no mission, no workspace or no input declares nothing.
  defp declared_inputs(run) do
    with run when is_map(run) <- run,
         mission_id when is_binary(mission_id) <-
           Map.get(run, :mission_id) || Map.get(run, "mission_id"),
         {:ok, mission} <-
           Ash.get(Harness.Execution.Mission, mission_id,
             authorize?: false,
             not_found_error?: false
           ),
         {:ok, workspace} <- workspace(run),
         ticket when is_binary(ticket) <- Map.get(run, :input) || Map.get(run, "input") do
      files = Harness.Mission.WorkspaceOps.list_files(workspace.path, "")

      {:ok, %{ticket: ticket, goal: goal(mission.goal_item), files: files}, workspace.path}
    else
      _ -> :none
    end
  end

  # The set-level goal the catalogue declares for the mission's item.
  # Best-effort: a catalogue the run's host no longer carries declares no
  # goal — the compiler compiles from the inputs that exist.
  defp goal(goal_item) when is_binary(goal_item) do
    case Harness.Mission.Catalogue.item(goal_item) do
      {:ok, item} -> item[:goal]
      _ -> nil
    end
  end

  defp goal(_), do: nil

  defp workspace(run) do
    with subject_type when subject_type in ["Harness.Mission.Workspace", "Mission.Workspace"] <-
           Map.get(run, :subject_type) || Map.get(run, "subject_type"),
         subject_id when is_binary(subject_id) <-
           Map.get(run, :subject_id) || Map.get(run, "subject_id"),
         {:ok, workspace} <-
           Ash.get(Harness.Mission.Workspace, subject_id,
             authorize?: false,
             not_found_error?: false
           ) do
      {:ok, workspace}
    else
      _ -> :none
    end
  end
end
