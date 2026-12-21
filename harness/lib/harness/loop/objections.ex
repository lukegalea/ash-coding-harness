defmodule Harness.Loop.ObjectionDecision do
  @moduledoc """
  The typed decision returned by the `Harness.Loop.Objections` static gates.

  Field names follow the omp-elixir-workbench gate decisions
  (`EditGateDecision` and `ClassifiedFile` in `src/gates.ts` /
  `src/ashfile.ts`); the workbench's string constants become atoms:

  * `action` — `:allow` (the workbench returns `null` when no gate
    applies), `:nudge`, or `:block`.
  * `kind` — `:ash` | `:elixir` | `nil` (the workbench `FileKind`).
  * `additional_context` / `reason` — the workbench's `additionalContext`
    / `reason` (a decision carries the one its action uses).

  `low_risk` and `markers` carry the evidence for the decision so a
  caller can refine it (e.g. a caller that skips the workbench's gate for
  test trees reads `low_risk`; a journaler records `markers`).
  """

  @type kind :: :ash | :elixir | nil
  @type action :: :allow | :nudge | :block

  defstruct path: nil,
            kind: nil,
            low_risk: false,
            markers: [],
            action: :allow,
            additional_context: nil,
            reason: nil

  @type t :: %__MODULE__{
          path: String.t() | nil,
          kind: kind(),
          low_risk: boolean(),
          markers: [String.t()],
          action: action(),
          additional_context: String.t() | nil,
          reason: String.t() | nil
        }
end

defmodule Harness.Loop.Objections do
  @moduledoc """
  Pure pre-compile static gates, ported from the omp-elixir-workbench
  (`src/gates.ts` / `src/ashfile.ts`).

  These consult a file's source text *before* anything is compiled or
  written, so the `ash_edit` facade and the `run_tests` path can route
  Ash DSL files through the Ash toolchain instead of letting an agent
  hand-edit compiled-contract files.

  Ported from the workbench:

  * `ash_tool?/1` and friends — `ASH_TOOL_RE`, the substring match over
    tool names (robust to `mcp__server_tool` prefixing).
  * `classify_file/2` — `classifyFile`: a file is Ash DSL when its
    source contains any DSL marker (substring match, the workbench
    semantics); non-Elixir paths never classify, so prose in docs cannot
    trip the gate.
  * `check_fast_file/2` — the fast gate: a file with no Ash DSL markers
    at all is clean (`action: :allow`); a DSL file raises an objection
    (`action: :nudge`) directing the caller to the compiled-contract
    tools.
  * `search_tool?/1` + `dsl_search_nudge/2` — `SEARCH_TOOLS` and the
    DSL search nudge (a text search aimed at DSL markers is steered to
    the Ash tools).

  As in the workbench, there are no side effects: every function returns
  a decision (or `nil` where the workbench does), and every function is
  total over its documented input types — never throws.

  The workbench's session-level gates (`editNudge`, `shouldBlockSession`)
  are deliberately NOT ported: they consume hook-layer session state
  (recent tools, evidence records, config) and are not pre-compile static
  file gates.

  Workbench tool names in the decision messages are adapted to the
  harness surface: the workbench's `ash_inspect` maps to the daemon's
  `ash_describe` card.
  """

  alias Harness.Loop.ObjectionDecision

  @doc """
  Writes a gate's `decision` as a `Harness.Objection` row and returns it.

  `ctx` names the run (`:run_id`), the gate (`:gate`) and, when the decision was about one call,
  that call's journal row (`:tool_call_id`). An `:allow` raised nothing, so nothing is written
  (`:ok`); a `:nudge` is written with severity `:nudge` and a `:block` with severity `:block`. A
  decision carries its text as `reason` (a block) or `additional_context` (a nudge). Never raises:
  an objection that cannot be kept must not stop the call it was about (`{:error, reason}`).
  """
  @spec record(ObjectionDecision.t() | nil, map(), keyword()) ::
          {:ok, struct()} | :ok | {:error, term()}
  def record(decision, ctx, opts \\ [])
  def record(nil, _ctx, _opts), do: :ok
  def record(%ObjectionDecision{action: :allow}, _ctx, _opts), do: :ok

  def record(%ObjectionDecision{} = decision, ctx, opts) do
    attrs = %{
      run_id: ctx.run_id,
      tool_call_id: Map.get(ctx, :tool_call_id),
      gate: ctx.gate,
      severity: decision.action,
      path: decision.path,
      reason: decision.reason || decision.additional_context,
      markers: decision.markers
    }

    Harness.Objection
    |> Ash.Changeset.for_create(
      :raise_objection,
      attrs,
      Keyword.put_new(opts, :authorize?, false)
    )
    |> Ash.create()
  rescue
    e -> {:error, Exception.message(e)}
  end

  @ash_tool_re ~r/ash_(describe|validate|can|search|context|forbidden|rules|transitions|process_graph|process_instance|processes|decisions|decision_evaluate|daemon_status|reload|inspect|edit)/

  @dsl_markers [
    "actions do",
    "attributes do",
    "relationships do",
    "policies do",
    "calculations do",
    "aggregates do",
    "code_interface",
    "use Ash.Resource",
    "use Ash.Domain",
    "def actions",
    "def attributes",
    "def relationships",
    "defp policy",
    "def calc",
    "def aggregate",
    "def code_interface"
  ]

  @search_tools MapSet.new(["grep", "find", "glob", "read"])

  @search_nudge_context "This is an Ash DSL question — call `ash_search` (or `ash_describe`) " <>
                          "instead of text search: grep cannot see transformer-injected " <>
                          "declarations or the compiled contract."

  ## ASH_TOOL_RE

  @doc "True when the tool name matches the workbench `ASH_TOOL_RE`."
  def ash_tool?(name) when is_binary(name), do: Regex.match?(@ash_tool_re, name)
  def ash_tool?(_name), do: false

  @doc "True when any of the recent tool names matches `ASH_TOOL_RE`."
  def has_ash_tool_usage?(recent_tools) when is_list(recent_tools),
    do: Enum.any?(recent_tools, &ash_tool?/1)

  def has_ash_tool_usage?(_recent_tools), do: false

  @doc "True when any recent tool is a symbol tool (lsp/serena) or an Ash tool."
  def has_symbol_tool_usage?(recent_tools) when is_list(recent_tools),
    do: Enum.any?(recent_tools, fn tool -> symbol_tool?(tool) or ash_tool?(tool) end)

  def has_symbol_tool_usage?(_recent_tools), do: false

  defp symbol_tool?(name) when is_binary(name), do: Regex.match?(~r/lsp|serena/i, name)
  defp symbol_tool?(_name), do: false

  ## File classification

  @doc "True when the path is an Elixir source file (`.ex` or `.exs`)."
  def elixir_path?(path) when is_binary(path) do
    String.ends_with?(path, ".ex") or String.ends_with?(path, ".exs")
  end

  def elixir_path?(_path), do: false

  @doc "True when the path is inside the test tree (the workbench's low-risk gate skip)."
  def test_path?(path) when is_binary(path) do
    path == "test" or String.starts_with?(path, "test/")
  end

  def test_path?(_path), do: false

  @doc "The DSL markers present in the source (substring match, workbench semantics)."
  def dsl_markers(source) when is_binary(source),
    do: Enum.filter(@dsl_markers, &String.contains?(source, &1))

  def dsl_markers(_source), do: []

  @doc """
  Classify a file by its source text.

  Returns `{:dsl, markers}` when the source declares Ash DSL (any marker
  present) or `{:non_dsl, []}` otherwise. Non-Elixir paths are never
  classified (the workbench `isElixirPath` gate), and non-binary sources
  classify as `{:non_dsl, []}` — the function never throws.
  """
  def classify_file(path, source) do
    if elixir_path?(path) and is_binary(source) do
      case dsl_markers(source) do
        [] -> {:non_dsl, []}
        markers -> {:dsl, markers}
      end
    else
      {:non_dsl, []}
    end
  end

  ## Fast file gate

  @doc """
  The fast gate for one file, as a `Harness.Loop.ObjectionDecision`.

  The workbench fast path: a file with no Ash DSL markers at all is
  clean (`action: :allow`). A DSL file raises an objection
  (`action: :nudge`) whose `additional_context` directs the caller to
  consult the compiled contract (`ash_describe`) and edit through
  `ash_edit` (dry-run → digest → write). `kind`, `markers` and
  `low_risk` carry the evidence; `reason` stays `nil` (no `:block`
  without gate config, which the workbench keeps in its config layer).
  """
  def check_fast_file(path, source) do
    path = path |> to_string()

    case classify_file(path, source) do
      {:non_dsl, _} ->
        %ObjectionDecision{
          path: path,
          kind: if(elixir_path?(path), do: :elixir, else: nil),
          low_risk: test_path?(path),
          markers: [],
          action: :allow
        }

      {:dsl, markers} ->
        %ObjectionDecision{
          path: path,
          kind: :ash,
          low_risk: test_path?(path),
          markers: markers,
          action: :nudge,
          additional_context: dsl_context(path)
        }
    end
  end

  defp dsl_context(path) do
    """
    Ash DSL file `#{path}` — consult the compiled contract first: call `ash_describe` \
    on the resource you are touching, and use `ash_edit` for entity-level \
    changes (dry-run → digest → write with a post-edit gate).
    """
  end

  ## DSL search nudge

  @doc "True when the tool is one of the workbench `SEARCH_TOOLS` (grep, find, glob, read)."
  def search_tool?(name) when is_binary(name), do: MapSet.member?(@search_tools, name)
  def search_tool?(_name), do: false

  @doc """
  The DSL search nudge gate.

  When a search tool is aimed at an Ash DSL marker (any of its string
  `pattern` / `query` / `path` / `paths` / `grep_keywords` args contains
  one), returns the nudge context string steering the caller to the
  compiled-contract tools; `nil` when no gate applies. Map keys may be
  atoms or strings; non-map input returns `nil`.
  """
  def dsl_search_nudge(tool_name, input) when is_map(input) do
    if search_tool?(tool_name) and has_marker_hit?(input) do
      @search_nudge_context
    else
      nil
    end
  end

  def dsl_search_nudge(_tool_name, _input), do: nil

  defp has_marker_hit?(input) do
    input
    |> marker_candidates()
    |> Enum.any?(fn candidate -> Enum.any?(@dsl_markers, &String.contains?(candidate, &1)) end)
  end

  defp marker_candidates(input) do
    Enum.flat_map(
      [:pattern, :query, :path, :paths, :grep_keywords],
      fn key -> candidate_strings(input[key] || input[Atom.to_string(key)]) end
    )
  end

  defp candidate_strings(value) when is_binary(value), do: [value]
  defp candidate_strings(value) when is_list(value), do: Enum.filter(value, &is_binary/1)
  defp candidate_strings(_value), do: []
end
