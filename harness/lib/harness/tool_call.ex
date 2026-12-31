defmodule Harness.ToolCall do
  @moduledoc """
  A journal row for one tool call of a run, and the home of the
  workspace tools.

  Each tool is a *custom* Ash action (returns a JSON string) whose
  implementation does the work — daemon card, local worktree operation,
  or the `ash_edit` facade — and journals the call here: `run_id`,
  `seq`, `tool`, the arguments, the result payload and the exit code.

  The vendor's `Run.Toolset` never runs custom actions in the loop
  (`in_loop?` requires `action.type == :read`); every tool call goes
  through the governed `Invocation` path — approval, then execution as
  the run's actor — exactly like the P2 `Note.record` effect. Each
  action declares `open_world?: true` so the executor runs it outside
  any database transaction (a `run_tests` call can take 15 minutes).

  The model-facing declarations live in the `tools` section (one per
  action); the run's toolset names them by target.
  """
  use Ash.Resource,
    domain: Harness.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    notifiers: [Harness.Events.Notifier],
    extensions: [AshAgent.Effects, AshAi],
    fragments: [AshAgent.ToolCall]

  postgres do
    table("tool_calls")
    repo(Harness.Repo)

    custom_indexes do
      index([:run_id])
    end
  end

  # Ash's string cast trims every argument that does not say `trim?: false` and turns
  # an empty (or, trimmed, a whitespace-only) one into nil unless `allow_empty?: true`.
  # That is right for an identifier (a path, a name, a selector) and wrong for text that
  # lands in a file: `kit_write` lost the trailing newline and the first line's
  # indent of every file and could not write an empty one, and a deletion through
  # `new_text: ""` was a missing argument. So the arguments whose bytes are
  # a file's, or the replacement of a snippet, keep exactly what the model sent:
  #
  #   * `@exact_text`: text that is matched or spliced as sent (`old_text`, a symbol's
  #     `new_source`, a section's `content`, an entity's `body`). It is not allowed to be
  #     empty: the tool that takes it says what is missing (`mode: delete` deletes).
  #   * `@exact_text_or_empty`: text whose empty string is a value: the whole content of a
  #     file (an empty file), the replacement of a snippet (a deletion).
  #
  # `old_text` is exact too: trimming only one of a replacement's two sides moves the
  # whitespace between them (an `old_text` ending in a newline against a trimmed
  # `new_text` joined two lines).
  @exact_text [trim?: false]
  @exact_text_or_empty [trim?: false, allow_empty?: true]

  actions do
    # The fragment's `record` writes the journal row (`Harness.ToolCall.Journal` numbers it) and
    # its `read` reads it. `record` is internal, called from the tool implementations, never
    # offered as a tool.

    # --- the workspace tools ----------------------------------------------
    #
    # Each is a custom action returning the tool's result as a JSON
    # string; the `tools` section below declares what the model sees.
    # `transaction? false`: the work is the implementation's, and an
    # open-world effect (15-minute test runs) must not hold a database
    # transaction.

    action :ash_describe, :string do
      description("Describe an Ash resource: its actions, arguments, identities and policies.")
      transaction?(false)

      argument(:resource, :string, allow_nil?: false)
      argument(:action, :string)

      run(Harness.ToolCall.Actions.AshDescribe)
    end

    action :ash_search, :string do
      description("Search the DSL by name or description.")
      transaction?(false)

      argument(:query, :string, allow_nil?: false)

      run(Harness.ToolCall.Actions.AshSearch)
    end

    action :ash_context, :string do
      description("Get the source context of a DSL element.")
      transaction?(false)

      argument(:name_path, :string, allow_nil?: false)

      run(Harness.ToolCall.Actions.AshContext)
    end

    action :ash_validate, :string do
      description("Validate DSL source and return errors.")
      transaction?(false)

      argument(:name_path, :string, allow_nil?: false)

      run(Harness.ToolCall.Actions.AshValidate)
    end

    action :ash_can, :string do
      description("Check whether an actor can perform an action.")
      transaction?(false)

      argument(:action, :string, allow_nil?: false)
      argument(:actor, :string)

      run(Harness.ToolCall.Actions.AshCan)
    end

    action :ash_forbidden, :string do
      description("Check whether an actor is forbidden from an action.")
      transaction?(false)

      argument(:action, :string, allow_nil?: false)
      argument(:actor, :string)

      run(Harness.ToolCall.Actions.AshForbidden)
    end

    action :ash_rules, :string do
      description("List the decision rules of a decision table or domain.")
      transaction?(false)

      argument(:resource, :string)

      run(Harness.ToolCall.Actions.AshRules)
    end

    action :ash_transitions, :string do
      description("List the transition rules of a resource.")
      transaction?(false)

      argument(:resource, :string)

      run(Harness.ToolCall.Actions.AshTransitions)
    end

    action :ash_processes, :string do
      description("List the process definitions of a resource.")
      transaction?(false)

      argument(:resource, :string)

      run(Harness.ToolCall.Actions.AshProcesses)
    end

    action :ash_process_instance, :string do
      description("Get one process instance by id.")
      transaction?(false)

      argument(:id, :string, allow_nil?: false)

      run(Harness.ToolCall.Actions.AshProcessInstance)
    end

    action :ash_decisions, :string do
      description("List the decision tables of a domain.")
      transaction?(false)

      argument(:domain, :string)

      run(Harness.ToolCall.Actions.AshDecisions)
    end

    action :ash_reload, :string do
      description("Reload the daemon's view of the code (after external changes).")
      transaction?(false)

      run(Harness.ToolCall.Actions.AshReload)
    end

    action :ash_daemon_status, :string do
      description("The daemon's current status (uptime, code version, watch state).")
      transaction?(false)

      run(Harness.ToolCall.Actions.AshDaemonStatus)
    end

    action :read_file, :string do
      description("Read one file of the workspace worktree.")
      transaction?(false)

      argument(:path, :string, allow_nil?: false)

      run(Harness.ToolCall.Actions.ReadFile)
    end

    action :list_files, :string do
      description("List the workspace worktree's files.")
      transaction?(false)

      argument(:prefix, :string)

      run(Harness.ToolCall.Actions.ListFiles)
    end

    action :run_tests, :string do
      description("""
      Run the workspace's tests (mix test in harness/) and report the outcome:
      summary counts and each failure's test, file:line and message. Narrow it
      with `target` (test paths or path:line, space-separated) and `tag`.
      """)

      transaction?(false)

      argument(:target, :string)
      argument(:tag, :string)

      run(Harness.ToolCall.Actions.RunTests)
    end

    action :ash_edit, :string do
      description("""
      Edit one DSL entity of the workspace. `name_path` (required) names the
      entity, e.g. "Harness.Note/attributes/priority". `op` is one of
      replace | create | insert-before | insert-after | delete (default
      replace). `body` is the entity's source text (required except for
      delete). Digest-guarded and compile-gated: a stale digest is refused, a
      broken edit reverts. If it reports a stale digest, re-read the file with
      read_file, then retry with the current content.
      """)

      transaction?(false)

      argument(:name_path, :string, allow_nil?: false)
      argument(:op, :string)
      argument(:body, :string, constraints: @exact_text)
      argument(:anchor, :string)
      argument(:position, :string)

      run(Harness.ToolCall.Actions.AshEdit)
    end

    # --- the coding kit (engine 3.1 ------------------------------
    #
    # Harness.Tools.Kit over AshAgentTools.Kit: omp-parity file and shell
    # tools on the mission worktree. The model-facing names are the `tool`
    # names below (read, grep, ...); the actions are prefixed so they never
    # collide with the resource's own `:read`.

    action :kit_read, :string do
      description("""
      Read a workspace file (or an art: handle from shell): numbered lines, 300 at a
      time. Returns `digest` (pass it to edit/write) and `next_offset` when more remains;
      the first page of a long file includes an outline (modules, functions, headings)
      so you can jump with `offset`.
      """)

      transaction?(false)
      argument(:path, :string, allow_nil?: false)
      argument(:offset, :integer)
      argument(:limit, :integer)
      run(Harness.ToolCall.Actions.KitRead)
    end

    action :kit_grep, :string do
      description("Search file contents (regex) across the workspace, grouped by file, paged.")
      transaction?(false)
      argument(:pattern, :string, allow_nil?: false)
      argument(:path, :string)
      argument(:glob, :string)
      argument(:ignore_case, :boolean)
      argument(:fixed, :boolean)
      argument(:offset, :integer)
      argument(:limit, :integer)
      run(Harness.ToolCall.Actions.KitGrep)
    end

    action :kit_glob, :string do
      description("List workspace files matching a glob pattern, e.g. \"harness/lib/**/*.ex\".")
      transaction?(false)
      argument(:pattern, :string, allow_nil?: false)
      argument(:limit, :integer)
      run(Harness.ToolCall.Actions.KitGlob)
    end

    action :kit_edit, :string do
      description("""
      Replace text in a file: `old_text` must occur exactly once (or pass replace_all);
      indentation differences are tolerated when the exact text is not found. Pass the
      `digest` from your last read to guard against a stale view. The result shows the
      changed lines and a diff, so you need not re-read the file to confirm.
      """)

      transaction?(false)
      argument(:path, :string, allow_nil?: false)
      argument(:old_text, :string, allow_nil?: false, constraints: @exact_text)
      argument(:new_text, :string, allow_nil?: false, constraints: @exact_text_or_empty)
      argument(:digest, :string)
      argument(:replace_all, :boolean)
      run(Harness.ToolCall.Actions.KitEdit)
    end

    # The intent-level edit: one model-facing edit tool
    # whose mechanism the harness routes deterministically through
    # `Harness.Edit.Route`. It replaces `edit`, `edit_symbol`,
    # `edit_section` and `edit_json` in the DEFAULT coder toolset since
    # the first draw's verdict (a second draw confirmed it); the four
    # explicit tools stay defined for the bench's zoo-retained arm until
    # a cleanup drops them.

    action :kit_apply_edit, :string do
      description("""
      Edit a file by intent: name `path` and EXACTLY ONE selector, and the
      harness applies it with the right mechanism — you never pick between
      edit tools.
      - `symbol` (Elixir, by name path as read's outline shows it, e.g.
        "Harness.Note.priority/0", "Harness.Note@moduledoc",
        "Harness.Note/actions/create"): replace it with `new_source` (whole
        definition, any indentation), insert beside it, or delete it. The
        file is formatted and compiled; an edit that breaks compilation is
        reverted.
      - `heading` (Markdown, heading path like "Setup > Postgres"): replace
        the section's body (`content`), append/prepend to it, insert a new
        section after it, or delete it.
      - `pointer` (JSON, pointer like "/a/0", "/-" appends to an array):
        set it to `value` (a JSON-encoded value — a number, bool, string,
        array or object), or delete it with mode "delete". Key order and
        indentation are kept.
      - `old_text` + `new_text` (any file): replace an exact snippet; send
        BOTH (new_text is never null; "" deletes old_text); `old_text` must
        occur exactly once (or pass replace_all); indentation differences
        are tolerated.
      Pass the file's `digest` to guard against a stale view: the one from
      your last read, or — once you have edited or written the file — the
      `digest` in that edit's result (every edit returns the new one).
      Edits to one file in the same turn invalidate each other's digest:
      send them one at a time, or as one call with a larger old_text.
      The result shows the changed lines and a diff: do not re-read the
      file to confirm. For an Elixir codemod across files use `rewrite`,
      and to create a file use `write`.
      """)

      transaction?(false)
      argument(:path, :string, allow_nil?: false)
      argument(:digest, :string)
      argument(:symbol, :string)
      argument(:new_source, :string, constraints: @exact_text)
      argument(:heading, :string)
      argument(:content, :string, constraints: @exact_text)
      argument(:mode, :string)
      argument(:pointer, :string)
      argument(:value, :string)
      argument(:old_text, :string, constraints: @exact_text)
      # `allow_empty?`: the Ash string cast turns "" into nil, and "" is the
      # documented way to delete.
      argument(:new_text, :string, constraints: @exact_text_or_empty)
      argument(:replace_all, :boolean)
      run(Harness.ToolCall.Actions.KitApplyEdit)
    end

    action :kit_write, :string do
      description(
        "Create a file (directories included), or overwrite one you have read (pass its digest)."
      )

      transaction?(false)
      argument(:path, :string, allow_nil?: false)
      argument(:content, :string, allow_nil?: false, constraints: @exact_text_or_empty)
      argument(:digest, :string)
      run(Harness.ToolCall.Actions.KitWrite)
    end

    action :kit_shell, :string do
      description("""
      Run one allow-listed command in the workspace (mix compile/test/format/ash.codegen,
      git status/diff/log/show, ls/cat/head/tail/wc/find...). `cd DIR` persists. No pipes or
      redirection. Long output is cut to its head and tail; the full output is an art: handle
      you can read.
      """)

      transaction?(false)
      argument(:command, :string, allow_nil?: false)
      argument(:timeout, :integer)
      run(Harness.ToolCall.Actions.KitShell)
    end

    # The ONE intent-level shell tool. The model declares
    # {verb, params} — the catalog (`Harness.Action.Catalog`) validates
    # against the typed verb declarations, the mission scope gates the
    # effect classes, the pure composer builds the invocation, and it
    # executes through the same shell path `shell` uses. A refused
    # declaration is a teaching error that names the allowed values.
    action :kit_run, :string do
      description("""
      Run a catalog verb by declaration — {verb, params}, never a string. Verbs:
      git.status/diff/log/clean/commit, mix.format/ash.codegen/test/eval/migrate, fs.ls/grep/rm.
      Paths are workspace-root-relative (under harness/ for the mix verbs). The catalog
      composes the command and runs it through the same shell path as `shell`; a refused
      declaration tells you the allowed values. git.push is declared but reserved: the
      mission scope gates it to a person, and its shape has no force field.
      """)

      transaction?(false)
      argument(:verb, :string, allow_nil?: false)
      argument(:params, :map)
      argument(:timeout, :integer)
      run(Harness.ToolCall.Actions.KitRun)
    end

    action :kit_test, :string do
      description("""
      Run the workspace's tests (mix test in harness/): summary counts and each failure's
      test, file:line and message. Narrow it with `target` (test paths or path:line) and `tag`.
      """)

      transaction?(false)
      argument(:target, :string)
      argument(:tag, :string)
      run(Harness.ToolCall.Actions.KitTest)
    end

    action :kit_diagnostics, :string do
      description("""
      Compile the workspace and report errors, plus warnings in the files you changed
      (standing warnings elsewhere are only counted).
      """)

      transaction?(false)
      run(Harness.ToolCall.Actions.KitDiagnostics)
    end

    # The typed stop: the run ends parked for a person with the reason as data
    # (`Harness.TypedStop`), never as a pass or a failed attempt.
    action :stop, :string do
      description("""
      Stop and hand the run to a person with a typed reason: environment_broken (what
      the run works in does not work), capability_missing (it needs a tool or access it
      was not given), test_looks_wrong (the check it is held to seems wrong),
      scope_must_change (the work does not fit the approved scope). Give `kind` and a
      short `detail`. For capability_missing or scope_must_change, optionally give
      `needed`: one to five entries. capability_missing entries are
      {"what": "tool"|"command"|"dependency"|"data"|"network"|"service", "name", "why"};
      scope_must_change entries are {"what": "path", "name": a repo-relative path or glob,
      "why"}. Nothing passes or fails: the run parks for a person, who resumes it with a
      note; `needed` is only a request and changes no permission, scope or verdict.
      """)

      transaction?(false)
      argument(:kind, :string, allow_nil?: false)
      argument(:detail, :string, allow_nil?: false)
      argument(:needed, :term)
      run(Harness.ToolCall.Actions.Stop)
    end

    # --- structured edits (engine 3.3 ----------------------------
    #
    # Edits by structure instead of by exact text: an Elixir symbol, a
    # Markdown section, a JSON pointer, an AST codemod. Elixir writes are
    # formatted and compile-gated in the worktree's own VM, and reverted
    # when they introduce an error in the edited file.

    action :kit_edit_symbol, :string do
      description("""
      Replace, insert next to, or delete an Elixir symbol by its name path (as read's
      outline shows it): a module, a function (all clauses, e.g. "Harness.Note.priority/0"),
      a DSL entity ("Harness.Note/actions/create"), "Mod.fun/2@doc", "Mod@moduledoc" or
      "Mod@attr". The file is formatted and compiled; an edit that breaks compilation is
      reverted. Returns the changed lines, a diff and the diagnostics.
      """)

      transaction?(false)
      argument(:path, :string, allow_nil?: false)
      argument(:symbol, :string, allow_nil?: false)
      argument(:new_source, :string, constraints: @exact_text)
      argument(:mode, :string)
      argument(:digest, :string)
      run(Harness.ToolCall.Actions.KitEditSymbol)
    end

    action :kit_edit_section, :string do
      description("""
      Edit a Markdown section by its heading path ("Setup > Postgres", or a unique heading):
      replace its body, append or prepend to it, insert a new section after it, or delete it.
      The heading tree is re-checked; content may only add headings deeper than the section.
      """)

      transaction?(false)
      argument(:path, :string, allow_nil?: false)
      argument(:heading, :string, allow_nil?: false)
      argument(:content, :string, constraints: @exact_text)
      argument(:mode, :string)
      argument(:digest, :string)
      run(Harness.ToolCall.Actions.KitEditSection)
    end

    action :kit_edit_json, :string do
      description("""
      Edit a JSON file by JSON pointer: a list of {"op": "set", "pointer": "/a/b", "value": ...}
      and {"op": "delete", "pointer": "/a/0"} operations, all or none. Key order and
      indentation are kept; pass `schema` (a JSON Schema file path) to validate the result.
      """)

      transaction?(false)
      argument(:path, :string, allow_nil?: false)
      argument(:operations, {:array, :map}, allow_nil?: false)
      argument(:schema, :string)
      argument(:digest, :string)
      run(Harness.ToolCall.Actions.KitEditJson)
    end

    action :kit_rewrite, :string do
      description("""
      An Elixir codemod by AST pattern: variables capture, _ is a wildcard, e.g. pattern
      "IO.inspect(expr, _)" -> replacement "dbg(expr)". Without apply: true it is a dry
      run returning match counts and sample diffs; review them, then call again with
      apply: true. Applied files are formatted and compile-gated (reverted on error).
      """)

      transaction?(false)
      argument(:pattern, :string, allow_nil?: false)
      argument(:replacement, :string, allow_nil?: false)
      argument(:paths, {:array, :string})
      argument(:inside, :string)
      argument(:not_inside, :string)
      argument(:apply, :boolean)
      run(Harness.ToolCall.Actions.KitRewrite)
    end

    action :memory_search, :string do
      description(
        "Search the harness memory records (hybrid keyword + vector) and return the top hits."
      )

      transaction?(false)

      argument(:query, :string, allow_nil?: false)
      argument(:k, :integer)
      argument(:scope, :string)

      run(Harness.ToolCall.Actions.MemorySearch)
    end

    # Slice 3.2: result handles over the journal (Harness.Loop.Handles).
    action :handle_peek, :string do
      description("Read part of a truncated tool result by its handle (tc:<id>).")
      transaction?(false)

      argument(:handle, :string, allow_nil?: false)
      argument(:offset, :integer)
      argument(:limit, :integer)

      run(Harness.ToolCall.Actions.HandlePeek)
    end

    action :handle_grep, :string do
      description("Search a truncated tool result by its handle (tc:<id>) for a substring.")
      transaction?(false)

      argument(:handle, :string, allow_nil?: false)
      argument(:pattern, :string, allow_nil?: false)
      argument(:context, :integer)

      run(Harness.ToolCall.Actions.HandleGrep)
    end
  end

  # These actions are generic `:action` (not `:read`), so they cannot declare
  # `read_only?: true` (the vendor's verifier accepts it only on an Ash `:read`
  # action, because "read-only" is a fact about the action's type). They are
  # read tools nonetheless: the model-facing annotation is `kind: :read`, and
  # the payload reaches the model because a generic action's returned value is
  # recorded on the invocation as `{"value" => ...}` — a `:read` action would
  # be summarized to a pointer only. All are `open_world?: true`, so none is
  # ever in-loop; every call goes through the governed Invocation path.
  #
  # The reads and searches also declare `idempotent?: true`: running one again
  # repeats nothing, so after a crash or an expired lease the vendor requeues
  # the call (`AshAgent.Invocation.Reconciler`) instead of marking it
  # `outcome_unknown` and parking the run for a person who is not there.
  # Edits, shell and tests leave it undeclared — the cautious reading; a
  # person settles those. The exception is `kit_write`: a whole-file write is
  # refused or converging on a re-run (an existing file is overwritten only
  # against a matching digest; a fresh create whose first attempt landed is
  # refused `exists_read_first`), written through temp-file + rename, so a
  # crash during one requeues instead of parking a person
  # (docs/design/direction-v2-remainder.md, durability question 2).
  # An edit's own writes besides the file: the journal row of the call, and the objection a refused
  # one is kept as. A description for the footprint; it refuses nothing.
  @journal_writes [{Harness.ToolCall, [:create]}, {Harness.Objection, [:create]}]

  effects do
    action(:ash_describe, kind: :read, idempotent?: true, open_world?: true)
    action(:ash_search, kind: :read, idempotent?: true, open_world?: true)
    action(:ash_context, kind: :read, idempotent?: true, open_world?: true)
    action(:ash_validate, kind: :read, idempotent?: true, open_world?: true)
    action(:ash_can, kind: :read, idempotent?: true, open_world?: true)
    action(:ash_forbidden, kind: :read, idempotent?: true, open_world?: true)
    action(:ash_rules, kind: :read, idempotent?: true, open_world?: true)
    action(:ash_transitions, kind: :read, idempotent?: true, open_world?: true)
    action(:ash_processes, kind: :read, idempotent?: true, open_world?: true)
    action(:ash_process_instance, kind: :read, idempotent?: true, open_world?: true)
    action(:ash_decisions, kind: :read, idempotent?: true, open_world?: true)
    action(:ash_reload, kind: :read, open_world?: true)
    action(:ash_daemon_status, kind: :read, idempotent?: true, open_world?: true)
    action(:read_file, kind: :read, idempotent?: true, open_world?: true)
    action(:list_files, kind: :read, idempotent?: true, open_world?: true)
    action(:run_tests, kind: :read, read_only?: false, open_world?: true, needs: [:tasks])
    action(:ash_edit, kind: :edit, destructive?: false, open_world?: true, edits: @journal_writes)
    action(:memory_search, kind: :read, idempotent?: true, open_world?: true, needs: [:http])
    action(:kit_read, kind: :read, idempotent?: true, open_world?: true)
    action(:kit_grep, kind: :search, idempotent?: true, open_world?: true)
    action(:kit_glob, kind: :search, idempotent?: true, open_world?: true)
    action(:kit_edit, kind: :edit, destructive?: false, open_world?: true, edits: @journal_writes)

    action(:kit_apply_edit,
      kind: :edit,
      destructive?: false,
      open_world?: true,
      edits: @journal_writes
    )

    action(:kit_write,
      kind: :edit,
      destructive?: false,
      idempotent?: true,
      open_world?: true,
      edits: @journal_writes
    )

    action(:kit_shell, kind: :execute, read_only?: false, open_world?: true, needs: [:tasks])
    # The catalog's declaration carries the effect class per verb;
    # the tool executes shell-shaped commands, so it rides kit_shell's lane.
    action(:kit_run, kind: :execute, read_only?: false, open_world?: true, needs: [:tasks])
    action(:kit_test, kind: :execute, read_only?: false, open_world?: true, needs: [:tasks])

    action(:kit_diagnostics,
      kind: :execute,
      read_only?: false,
      open_world?: true,
      needs: [:tasks]
    )

    action(:stop, kind: :read, idempotent?: true)

    action(:kit_edit_symbol,
      kind: :edit,
      destructive?: false,
      open_world?: true,
      edits: @journal_writes
    )

    action(:kit_edit_section,
      kind: :edit,
      destructive?: false,
      open_world?: true,
      edits: @journal_writes
    )

    action(:kit_edit_json,
      kind: :edit,
      destructive?: false,
      open_world?: true,
      edits: @journal_writes
    )

    action(:kit_rewrite,
      kind: :edit,
      destructive?: false,
      open_world?: true,
      edits: @journal_writes
    )

    action(:handle_peek, kind: :read, idempotent?: true, open_world?: true)
    action(:handle_grep, kind: :read, idempotent?: true, open_world?: true)
  end

  tools do
    tool :ash_describe, :ash_describe do
      argument :resource, :string do
        description("The resource's module name, e.g. \"Harness.Note\".")
        allow_nil?(false)
      end

      argument :action, :string do
        description("Optional: one action name to describe in detail.")
      end
    end

    tool :ash_search, :ash_search do
      argument :query, :string do
        description("The search text (matched against names and descriptions).")
        allow_nil?(false)
      end
    end

    tool :ash_context, :ash_context do
      argument :name_path, :string do
        description("The element's name path, e.g. \"Harness.Note/attributes/text\".")
        allow_nil?(false)
      end
    end

    tool :ash_validate, :ash_validate do
      argument :name_path, :string do
        description("The element to validate.")
        allow_nil?(false)
      end
    end

    tool :ash_can, :ash_can do
      argument :action, :string do
        description("\"Resource.action\", e.g. \"Harness.Note.record\".")
        allow_nil?(false)
      end

      argument :actor, :string do
        description("Optional: whose authority to check (default: the run's actor).")
      end
    end

    tool :ash_forbidden, :ash_forbidden do
      argument :action, :string do
        description("\"Resource.action\".")
        allow_nil?(false)
      end

      argument :actor, :string do
        description("Optional: whose authority to check.")
      end
    end

    tool :ash_rules, :ash_rules do
      argument :resource, :string do
        description("Optional: narrow to one resource's decision rules.")
      end
    end

    tool :ash_transitions, :ash_transitions do
      argument :resource, :string do
        description("Optional: narrow to one resource.")
      end
    end

    tool :ash_processes, :ash_processes do
      argument :resource, :string do
        description("Optional: narrow to one resource.")
      end
    end

    tool :ash_process_instance, :ash_process_instance do
      argument :id, :string do
        description("The process instance id.")
        allow_nil?(false)
      end
    end

    tool :ash_decisions, :ash_decisions do
      argument :domain, :string do
        description("Optional: narrow to one domain.")
      end
    end

    tool :ash_reload, :ash_reload do
    end

    tool :ash_daemon_status, :ash_daemon_status do
    end

    tool :read_file, :read_file do
      argument :path, :string do
        description("The file's path, relative to the workspace root.")
        allow_nil?(false)
      end
    end

    tool :list_files, :list_files do
      argument :prefix, :string do
        description("Optional: only files whose path starts with this prefix.")
      end
    end

    tool :run_tests, :run_tests do
      argument :target, :string do
        description(
          "Optional: test files or file:line to run, space-separated, e.g. \"test/harness/note_test.exs:12\". Default: the whole suite."
        )
      end

      argument :tag, :string do
        description("Optional: run only tests with this tag (mix test --only TAG).")
      end
    end

    tool :ash_edit, :ash_edit do
      argument :name_path, :string do
        description("The entity's name path, e.g. \"Harness.Note/attributes/priority\".")
        allow_nil?(false)
      end

      argument :op, :string do
        description("replace (default), create, insert-before, insert-after or delete.")
      end

      argument :body, :string do
        description("The entity's source text. Required for every op except \"delete\".")
      end

      argument :anchor, :string do
        description("Optional: the element a create/insert places beside.")
      end

      argument :position, :string do
        description("With \"anchor\": \"before\" or \"after\" (default).")
      end
    end

    tool :read, :kit_read do
      argument :path, :string do
        description("The file's path relative to the workspace root, or an art: handle.")
        allow_nil?(false)
      end

      argument :offset, :integer do
        description("Optional: the first line to read (1-based).")
      end

      argument :limit, :integer do
        description("Optional: how many lines (default 300).")
      end
    end

    tool :grep, :kit_grep do
      argument :pattern, :string do
        description("A regular expression (or literal text with fixed: true).")
        allow_nil?(false)
      end

      argument :path, :string do
        description("Optional: a file or directory to search in, e.g. \"harness/lib\".")
      end

      argument :glob, :string do
        description("Optional: only files matching this glob, e.g. \"*.ex\".")
      end

      argument :ignore_case, :boolean do
        description("Optional: case-insensitive.")
      end

      argument :fixed, :boolean do
        description("Optional: treat the pattern as literal text.")
      end

      argument :offset, :integer do
        description("Optional: matches to skip (from next_offset).")
      end

      argument :limit, :integer do
        description("Optional: matches per page (default 100).")
      end
    end

    tool :glob, :kit_glob do
      argument :pattern, :string do
        description("A glob, e.g. \"harness/lib/**/*.ex\" or \"**/*_test.exs\".")
        allow_nil?(false)
      end

      argument :limit, :integer do
        description("Optional: the maximum number of paths (default 500).")
      end
    end

    tool :edit, :kit_edit do
      argument :path, :string do
        description("The file to edit.")
        allow_nil?(false)
      end

      argument :old_text, :string do
        description(
          "The exact text to replace (copy it from read, without the line-number prefix)."
        )

        allow_nil?(false)
      end

      argument :new_text, :string do
        description("The replacement text.")
        allow_nil?(false)
      end

      argument :digest, :string do
        description("Optional: the digest from your last read of this file.")
      end

      argument :replace_all, :boolean do
        description("Optional: replace every occurrence.")
      end
    end

    tool :apply_edit, :kit_apply_edit do
      argument :path, :string do
        description("The file to edit.")
        allow_nil?(false)
      end

      argument :digest, :string do
        description(
          "The file's current digest: from your last read of it, or from the result of your last edit or write of it (each returns the new digest). Do not send two edits to one file in the same turn: the first changes the digest."
        )
      end

      argument :symbol, :string do
        description(
          "Selector (Elixir): the name path, e.g. \"Harness.Note.priority/0\", \"Harness.Note@moduledoc\", \"Harness.Note/actions/create\"."
        )
      end

      argument :new_source, :string do
        description(
          "With symbol only: the symbol's new source (whole definition, all clauses, any indentation). Omit for delete. For an old_text edit send new_text."
        )
      end

      argument :heading, :string do
        description(
          "Selector (Markdown): the heading path, e.g. \"Guide > Setup\", or a heading unique in the file."
        )
      end

      argument :content, :string do
        description("With heading only: the Markdown to place. Omit for delete.")
      end

      argument :mode, :string do
        description(
          "With symbol: replace (default), insert_before, insert_after or delete. With heading: replace (the body, default), append, prepend, insert_after or delete. With pointer: set (default) or delete."
        )
      end

      argument :pointer, :string do
        description(
          "Selector (JSON): the JSON pointer, e.g. \"/a/0\"; \"/-\" appends to an array."
        )
      end

      argument :value, :string do
        description(
          "With pointer: the value to set, JSON-encoded — a number, boolean, string, array or object (e.g. \"42\", \"true\", \"{\\\"a\\\":1}\")."
        )
      end

      argument :old_text, :string do
        description(
          "Selector (any file): the exact text to replace (copy it from read, without the line-number prefix); must occur exactly once unless replace_all. Always send new_text with it."
        )
      end

      argument :new_text, :string do
        description(
          "With old_text: REQUIRED, never null — the replacement text; the empty string \"\" deletes old_text."
        )
      end

      argument :replace_all, :boolean do
        description("With old_text: replace every occurrence.")
      end
    end

    tool :write, :kit_write do
      argument :path, :string do
        description("The file to create or overwrite.")
        allow_nil?(false)
      end

      argument :content, :string do
        description("The whole file's content.")
        allow_nil?(false)
      end

      argument :digest, :string do
        description("Required to overwrite an existing file: the digest from your read.")
      end
    end

    tool :shell, :kit_shell do
      argument :command, :string do
        description("One command, e.g. \"mix compile\", \"git diff\", \"cd harness\".")
        allow_nil?(false)
      end

      argument :timeout, :integer do
        description("Optional: seconds (default 600, at most 1800; a larger value is refused).")
      end
    end

    tool :run, :kit_run do
      argument :verb, :string do
        description(
          "The catalog verb: \"git.status\", \"git.diff\", \"git.log\", \"git.clean\", " <>
            "\"git.commit\", \"mix.format\", \"mix.codegen\", \"mix.test\", \"mix.eval\", " <>
            "\"mix.migrate\", \"fs.ls\", \"fs.grep\", \"fs.rm\"."
        )

        allow_nil?(false)
      end

      argument :params, :map do
        description(
          ~S(The verb's arguments as an object, e.g. {"paths": ["harness/lib/harness/note.ex"]} — ) <>
            "workspace-root-relative paths; the verb's refusal names its allowed values when a " <>
            "declaration is off-shape."
        )
      end

      argument :timeout, :integer do
        description("Optional: seconds (default 600, at most 1800; a larger value is refused).")
      end
    end

    tool :test, :kit_test do
      argument :target, :string do
        description(
          "Optional: test files or file:line, space-separated, e.g. \"test/harness/note_test.exs:12\"."
        )
      end

      argument :tag, :string do
        description("Optional: run only tests with this tag.")
      end
    end

    tool :diagnostics, :kit_diagnostics do
    end

    tool :stop, :stop do
      argument :kind, :string do
        description(
          "Why the run cannot go on: \"environment_broken\", \"capability_missing\", " <>
            "\"test_looks_wrong\" or \"scope_must_change\"."
        )

        allow_nil?(false)
      end

      argument :detail, :string do
        description("Short text for the person: what is wrong and what would unblock it.")
        allow_nil?(false)
      end

      argument :needed, {:array, :map} do
        description(
          "Optional structured request for capability_missing or scope_must_change: 1-5 entries. " <>
            "capability_missing: {\"what\": \"tool\"|\"command\"|\"dependency\"|\"data\"|\"network\"|\"service\", " <>
            "\"name\", \"why\"}; scope_must_change: {\"what\": \"path\", \"name\": repo-relative path or glob, " <>
            "\"why\"}. A request only; nothing is granted automatically."
        )

        allow_nil?(true)
      end
    end

    tool :edit_symbol, :kit_edit_symbol do
      argument :path, :string do
        description("The Elixir file, e.g. \"harness/lib/harness/note.ex\".")
        allow_nil?(false)
      end

      argument :symbol, :string do
        description(
          "The name path, e.g. \"Harness.Note.priority/0\", \"Harness.Note@moduledoc\", \"Harness.Note/actions/create\"."
        )

        allow_nil?(false)
      end

      argument :new_source, :string do
        description(
          "The symbol's new source (whole definition, all clauses, any indentation). Omit for delete."
        )
      end

      argument :mode, :string do
        description("Optional: replace (default), insert_before, insert_after or delete.")
      end

      argument :digest, :string do
        description("Optional: the digest from your last read of this file.")
      end
    end

    tool :edit_section, :kit_edit_section do
      argument :path, :string do
        description("The Markdown file.")
        allow_nil?(false)
      end

      argument :heading, :string do
        description(
          "The heading path, e.g. \"Guide > Setup\", or a heading that is unique in the file."
        )

        allow_nil?(false)
      end

      argument :content, :string do
        description("The Markdown to place. Omit for delete.")
      end

      argument :mode, :string do
        description(
          "Optional: replace (the body, default), append, prepend, insert_after (a new section, with its heading) or delete."
        )
      end

      argument :digest, :string do
        description("Optional: the digest from your last read of this file.")
      end
    end

    tool :edit_json, :kit_edit_json do
      argument :path, :string do
        description("The JSON file.")
        allow_nil?(false)
      end

      argument :operations, {:array, :map} do
        description(
          "Operations in order: {\"op\": \"set\", \"pointer\": \"/a/b\", \"value\": ...} or {\"op\": \"delete\", \"pointer\": \"/a/0\"}; \"/-\" appends to an array."
        )

        allow_nil?(false)
      end

      argument :schema, :string do
        description("Optional: a JSON Schema file to validate the result against.")
      end

      argument :digest, :string do
        description("Optional: the digest from your last read of this file.")
      end
    end

    tool :rewrite, :kit_rewrite do
      argument :pattern, :string do
        description("An Elixir AST pattern, e.g. \"IO.inspect(expr, _)\".")
        allow_nil?(false)
      end

      argument :replacement, :string do
        description("The replacement, using the pattern's variables, e.g. \"dbg(expr)\".")
        allow_nil?(false)
      end

      argument :paths, {:array, :string} do
        description(
          "Optional: files or globs, e.g. [\"harness/lib/**/*.ex\"] (default: harness/lib and harness/test)."
        )
      end

      argument :inside, :string do
        description("Optional: only matches inside an ancestor matching this pattern.")
      end

      argument :not_inside, :string do
        description("Optional: skip matches inside an ancestor matching this pattern.")
      end

      argument :apply, :boolean do
        description("Optional: true to write the changes (default: a dry-run preview).")
      end
    end

    tool :memory_search, :memory_search do
      argument :query, :string do
        description("The search text.")
        allow_nil?(false)
      end

      argument :k, :integer do
        description("Optional: the maximum number of hits to return (default 5).")
      end

      argument :scope, :string do
        description("Optional: the memory scope (default \"project\").")
      end
    end

    tool :handle_peek, :handle_peek do
      argument :handle, :string do
        description("The handle a truncated result names, e.g. \"tc:0b6f...\".")
        allow_nil?(false)
      end

      argument :offset, :integer do
        description("Optional: the character offset to read from (default 0).")
      end

      argument :limit, :integer do
        description("Optional: how many characters to read (default 4000, at most 16000).")
      end
    end

    tool :handle_grep, :handle_grep do
      argument :handle, :string do
        description("The handle a truncated result names, e.g. \"tc:0b6f...\".")
        allow_nil?(false)
      end

      argument :pattern, :string do
        description("The text to find (case-insensitive substring).")
        allow_nil?(false)
      end

      argument :context, :integer do
        description(
          "Optional: context around each match, in hundreds of characters (default 2, at most 10)."
        )
      end
    end
  end

  policies do
    policy do
      description("owners run the workspace tools")
      authorize_if(actor_attribute_equals(:roles, ["owner"]))
    end
  end
end

