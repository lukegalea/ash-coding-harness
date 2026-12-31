defmodule Harness.Dev.Seeds do
  @moduledoc """
  The seeds for a fresh harness database: the repository files the agent
  may read, the project catalog entry, and the published `coder` agent
  version. Idempotent: re-running replaces the file contents and reuses
  what already exists.
  """
  alias Harness.{Catalog, Execution, RepoFile}
  require Ash.Query

  @files [
    "AGENTS.md",
    "README.md",
    "devenv.nix",
    "docs/model-registry.md"
  ]

  # Delegates to the host identity module rather than inlining the map: a
  # call is a real reference, so the module gets loaded in every script and
  # worker that builds an actor (the vendor's raw function_exported?/3 check
  # in Run.Changes.Start reads an unloaded module as "not implemented").
  def owner, do: Harness.Execution.Identity.owner_actor()

  @doc "Seed everything. `repo_root` is the working tree the files come from."
  def run(repo_root, owner \\ owner()) do
    seed_repo_files(repo_root, owner)
    seed_project(repo_root, owner)
    seed_agent(owner)
    seed_roles(owner)

    :ok
  end

  @doc """
  Publish the four role agents (`Harness.Execution.Roles`). Idempotent: an agent whose declared
  content is already the key's latest version writes nothing; a changed declaration writes a new
  draft, which is published.
  """
  def seed_roles(owner \\ owner()) do
    for agent <- Harness.Execution.Roles.agents() do
      version =
        Execution.AgentVersion
        |> Ash.ActionInput.for_action(:register_from_code, %{agent: agent}, actor: owner)
        |> Ash.run_action!()

      case version.status do
        :draft ->
          Ash.update!(version, %{authority: %{"type" => "requester"}},
            action: :apply_publish,
            actor: owner
          )

        _published_or_retired ->
          version
      end
    end
  end

  defp seed_repo_files(repo_root, owner) do
    @files
    |> Enum.filter(fn name -> File.exists?(Path.join(repo_root, name)) end)
    |> Enum.each(fn name ->
      content = File.read!(Path.join(repo_root, name))

      case Ash.create(
             RepoFile,
             %{name: Path.basename(name), path: name, content: content},
             action: :seed,
             actor: owner,
             # Target the seeded file by its path (the `unique_path`
             # identity). `upsert_fields: :replace_all` is NOT an option: it
             # expands to every attribute (including the uuid `id` and the
             # `:term`-typed `content`), which Ash 3.37 fails validation on
             # (`Required` on every input). The action's documented
             # behaviour — "insert or replace by path" — is the identity.
             upsert?: true,
             upsert_identity: :unique_path
           ) do
        {:ok, _record} ->
          :ok

        {:error, other} ->
          raise "seed of #{name} failed: #{inspect(other)}"
      end
    end)
  end

  defp seed_project(repo_root, owner) do
    path = Path.expand(repo_root)

    case Ash.create(
           Catalog.Project,
           %{path: path, vcs: "git"},
           action: :register,
           actor: owner,
           upsert?: true,
           upsert_identity: :unique_path
         ) do
      {:ok, _project} ->
        :ok

      {:error, other} ->
        raise "project registration failed: #{inspect(other)}"
    end
  end

  defp seed_agent(owner) do
    # The seed is the source of truth for the agent versions' definitions:
    # for each key, retire whatever is published, then create + publish
    # fresh. Versions are immutable once published (the vendor stamps
    # toolset target digests at publish and a run pinned to a drifted
    # version fails `definition_drift`), so changing the toolset or the
    # limits here takes effect by rotation, not by editing. Runs already
    # pinned to a retired version keep its old limits (retired versions are
    # checked like published ones); only NEW runs start on the new version
    # (vendor start: latest published).
    #
    # Two versions, one toolset (scoped tours converge faster, so
    # sequential missions"):
    # - "coder" (10800 s): the open-ended workhorse. Unscoped runs on a 27B
    #   can burn a full envelope without sealing, so they keep the big one.
    # - "coder-p3" (5400 s): scoped acceptance tours converge in minutes;
    #   the deadline is the cost guard for a degenerate one.
    versions = [
      %{key: "coder", deadline: 10_800},
      %{key: "coder-p3", deadline: 5_400},
      # A/B bench (plan A2.6): a 2700 s deadline so the harness arm's enforced
      # wall cap equals the omp arms' `--max-time 45m`. The bench driver sets
      # HARNESS_BENCH_AGENT=coder-bench (run_bench.exs reads it).
      %{key: "coder-bench", deadline: 2_700},
      # The `coder-bench-wall` variant matches a competitor arm's 45-minute
      # wall cap with the call/step/token budgets raised out of the way.
      %{
        key: "coder-bench-wall",
        deadline: 2_700,
        max_steps: 10_000,
        max_tool_calls: 10_000,
        token_budget: 100_000_000
      }
    ]

    for %{key: key, deadline: deadline} = spec <- versions do
      # The induced-clause block rides only when a person has
      # recorded an accepted clause set (config `:coder_clauses_set`) and
      # the `:coder_clauses` flag is on — `adorn/1` returns the base
      # byte-identical otherwise. Proposal-only: nothing enters the
      # instructions without a passed A/B.
      {base_instructions, clause_entries} =
        Harness.Induction.CoderPrompts.adorn(instructions())

      {:ok, published} =
        Ash.read(
          Ash.Query.filter(
            Ash.Query.new(Execution.AgentVersion),
            key: key,
            status: :published
          ),
          actor: owner
        )

      for v <- published do
        # A concurrent seeder may have retired this version first (two parallel
        # workspace setups seed the same agent): a stale record here means the
        # retire already happened, which is the state this step wants.
        Ash.update(v, %{}, action: :retire, actor: owner)
        |> case do
          {:ok, _retired} -> :ok
          {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{} | _]}} -> :ok
          {:error, reason} -> raise reason
        end
      end

      {:ok, draft} =
        Ash.create(
          Execution.AgentVersion,
          %{
            key: key,
            # Slice 3.2: the economy section (Harness.Loop.Economy) rides on
            # every coder version's instructions.
            instructions: base_instructions <> Harness.Loop.Economy.prompt(),
            model_profile: "default",
            toolset: [
              # The `full` profile (engine 3.1): the coding kit gives
              # tool-level parity with omp's read/edit/write/bash/grep/glob.
              # It replaces read_file/list_files/run_tests and the seeded
              # RepoFile snapshot tools (a stale second copy of the tree).
              %{"target" => "Harness.ToolCall.kit_read"},
              %{"target" => "Harness.ToolCall.kit_grep"},
              %{"target" => "Harness.ToolCall.kit_glob"},
              # The intent-level edit: ONE edit tool whose
              # mechanism (symbol / heading / pointer / old_text) the
              # harness routes deterministically (Harness.Edit.Route). It
              # replaces the four explicit edit tools (edit /
              # edit_symbol / edit_section / edit_json) in the default:
              # the first draw routed 73 calls (82% text, 7% symbol) with zero
              # steering, 9/11 tickets at equal accuracy, −16% wall and
              # −12% calls vs the four-tool zoo — adopted
              # on the same evidence bar as EditPolicy (a confirming fire,
              # the second draw, guards the adoption; docs/design/intent-plane.md).
              %{"target" => "Harness.ToolCall.kit_apply_edit"},
              %{"target" => "Harness.ToolCall.kit_write"},
              # The intent-level `run` replaces raw `shell` by default
              # (the confirming draw earned it); HARNESS_ACTION_CATALOG=0
              # keeps `shell`.
              %{"target" => Harness.Action.Catalog.published_shell_tool()},
              %{"target" => "Harness.ToolCall.kit_test"},
              %{"target" => "Harness.ToolCall.kit_diagnostics"},
              # The typed stop: a run that cannot go on hands itself to a person with the
              # reason as data (`Harness.TypedStop`), instead of failing or guessing.
              %{"target" => "Harness.ToolCall.stop"},
              # AST codemod across files (engine 3.3).
              %{"target" => "Harness.ToolCall.kit_rewrite"},
              %{"target" => "Harness.Note.record"},
              %{"target" => "Harness.ToolCall.ash_describe"},
              %{"target" => "Harness.ToolCall.ash_search"},
              %{"target" => "Harness.ToolCall.ash_context"},
              %{"target" => "Harness.ToolCall.ash_validate"},
              %{"target" => "Harness.ToolCall.ash_can"},
              %{"target" => "Harness.ToolCall.ash_forbidden"},
              %{"target" => "Harness.ToolCall.ash_rules"},
              %{"target" => "Harness.ToolCall.ash_transitions"},
              %{"target" => "Harness.ToolCall.ash_processes"},
              %{"target" => "Harness.ToolCall.ash_process_instance"},
              %{"target" => "Harness.ToolCall.ash_decisions"},
              %{"target" => "Harness.ToolCall.ash_reload"},
              %{"target" => "Harness.ToolCall.ash_daemon_status"},
              %{"target" => "Harness.ToolCall.ash_edit"},
              # Slice 3.2: memory reads and result handles.
              %{"target" => "Harness.ToolCall.memory_search"},
              %{"target" => "Harness.ToolCall.handle_peek"},
              %{"target" => "Harness.ToolCall.handle_grep"}
            ]
            |> then(fn toolset ->
              if introspection_tools?(),
                do: toolset,
                else:
                  Enum.reject(toolset, &(&1["target"] in @introspection_targets))
            end),
            # Publish requires ALL of max_steps, max_tool_calls, deadline
            # (seconds), token_budget, max_repairs (vendor guard, one
            # "limits: X is not set" each). A describe+edit+confirm task
            # made 23 tool calls in 10 steps on 2026-11-16 and parked on
            # the 20-call limit, so the limits are 5x that: the token
            # budget and the deadline are the real cost controls, and the
            # step/call limits only catch a degenerate tool-loop.
            #
            # 1 M tokens (the budget is cumulative
            # across turns, and an exploring agent replays every result on
            # every turn — a 13-call tour of this 4.3 MB repo burned 255 k
            # of the 250 k budget and parked before its final answer. The
            # model window (262 k tokens) is the real per-call constraint,
            # and the 32 KB tool-result cap keeps cumulative history far
            # under it (~10-15 k tokens per call), so the budget is a cost
            # guard with 4-10x window headroom: it catches a degenerate
            # loop, it does not kill a long-but-legitimate tour.
            #
            # 2 M tokens: a self-build tour
            # The budgets sit above every legitimate tour's observed use
            # but below where a degenerate loop could outrun the hard
            # limits: on a degenerate loop the 100-call limit or the
            # deadline binds first, so the token budget is the generous
            # outer guard.
            limits: %{
              max_steps: Map.get(spec, :max_steps, 100),
              max_tool_calls: Map.get(spec, :max_tool_calls, 100),
              deadline: deadline,
              token_budget: Map.get(spec, :token_budget, 2_000_000),
              max_repairs: 3
            },
            # `output_type` must name an Ash type whose atom exists
            # (`String.to_existing_atom`, vendor run/output.ex: "string" is
            # the attribute default and always resolves; "text" only worked
            # when something else had already generated the atom).
            output_type: "string"
          },
          action: :create_draft,
          actor: owner
        )

      {:ok, published_version} =
        Ash.update(
          draft,
          %{authority: %{"type" => "requester"}},
          action: :apply_publish,
          actor: owner
        )

      # The clause application is an Intent-surface row per
      # applied clause (empty when no block rides). run_id = the published
      # version's id — the durable unit the decision governs.
      Harness.Induction.CoderPrompts.record_application(
        published_version.id,
        key,
        clause_entries
      )
    end
  end

  # The daemon-backed introspection bullet of the agent instructions;
  # replaced with a withheld line when `:introspection_tools` is off (the
  # bench's legibility arm).
  @daemon_bullet """
  Daemon tools (ask about the workspace's Ash code as a compiled domain):
  - ash_describe, ash_search, ash_context, ash_validate: inspect the DSL.
  - ash_can, ash_forbidden, ash_rules, ash_transitions, ash_processes,
    ash_process_instance, ash_decisions: introspect the domain's behavior.
  - ash_daemon_status: check the daemon is alive.
  - ash_reload: reload the daemon's view after code changes.
  """


  # The daemon-backed introspection toolset targets (AshAgentTools cards).
  # `ash_edit` is NOT one: it is the edit facade, not introspection.
  @introspection_targets ~w(
    Harness.ToolCall.ash_describe Harness.ToolCall.ash_search
    Harness.ToolCall.ash_context Harness.ToolCall.ash_validate
    Harness.ToolCall.ash_can Harness.ToolCall.ash_forbidden
    Harness.ToolCall.ash_rules Harness.ToolCall.ash_transitions
    Harness.ToolCall.ash_processes Harness.ToolCall.ash_process_instance
    Harness.ToolCall.ash_decisions Harness.ToolCall.ash_reload
    Harness.ToolCall.ash_daemon_status
  )

  defp introspection_tools?,
    do: Application.get_env(:harness, :introspection_tools, true)

  @doc false
  def instructions do
    base = """
    You are the Ash harness agent, working in your mission's workspace (a
    full copy of the harness repository, with its vendor dependencies).

    Workspace tools (your workspace: the repository root; the Mix project
    is in harness/):
    - glob / grep: find files by pattern and search contents. Start here
      instead of reading whole directories.
    - read: numbered lines, 300 at a time; long files open with an outline
      (modules, functions, headings) so you can jump with `offset`. Keep the
      `digest` it returns.
    - apply_edit: edit a file by intent — pass the path, the file's digest
      (from your read, or from the result of your last edit of it), and
      EXACTLY ONE selector; the harness applies it with the matching
      mechanism. Do not send two edits to one file in the same turn: the
      first changes the digest and the rest are refused as stale.
      * symbol (Elixir): replace, insert beside, or delete a whole function,
        @doc, attribute or DSL entity by its name path from read's outline
        (e.g. "Harness.Note.priority/0", "Harness.Note@moduledoc"); it
        formats and compile-checks, reverting a breaking edit.
      * heading (Markdown): replace a section's body by heading path
        ("Setup > Postgres"), append or prepend to it, insert a new section
        after it, or delete it.
      * pointer (JSON): set or delete by JSON pointer ("/a/0"); key order
        and indentation are kept.
      * old_text + new_text: a small in-line exact-text replace — send both
        (new_text "" deletes); old_text must occur exactly once, or pass
        replace_all. The result shows the changed lines and a diff:
        do not re-read the file to confirm an edit.
    - write: create a new file (or overwrite one you read, with its digest).
    - rewrite: an AST codemod across files (pattern -> replacement). It
      previews first (match counts and sample diffs); apply: true writes.
    - test: run tests and get each failure's test, file:line and message.
      Pass `target` (the test file or file:line you changed); run the whole
      suite only once, at the end.
    - diagnostics: compile and get errors plus warnings in the files you
      changed.
    - shell: one allow-listed command (mix compile/format/ash.codegen, git
      status/diff/log, ls...). No pipes. Long output comes back as head and
      tail plus an art: handle you can read.
    - ash_edit: edit one Ash DSL entity by name path (digest-guarded,
      compile-gated); use apply_edit for everything else.

    Daemon tools (ask about the workspace's Ash code as a compiled domain):
    - ash_describe, ash_search, ash_context, ash_validate: inspect the DSL.
    - ash_can, ash_forbidden, ash_rules, ash_transitions, ash_processes,
      ash_process_instance, ash_decisions: introspect the domain's behavior.
    - ash_daemon_status: check the daemon is alive.
    - ash_reload: reload the daemon's view after code changes.

    Answer:
    - record: write a note recording what you found (your final answer is
      recorded as a note).

    Work economically: batch independent lookups, read only the ranges you
    need, never re-read a file just to confirm an edit, verify once with the
    narrowest test that covers your change, then record and answer.
    When a question is about a resource's schema or state, answer it with
    ash_describe rather than re-reading source files: it is more direct
    and keeps your token history small.
    """

    shell_bullet = """
    - shell: one allow-listed command (mix compile/format/ash.codegen, git
      status/diff/log, ls...). No pipes. Long output comes back as head and
      tail plus an art: handle you can read.
    """

    run_bullet = """
    - run: the catalog — declare {verb, params}, never a string. Verbs:
      git.status / git.diff / git.log / git.clean / git.commit,
      mix.format / mix.codegen / mix.test / mix.eval / mix.migrate (env: dev|test),
      fs.ls / fs.grep / fs.rm. No cd is needed: every verb runs where it
      belongs. Paths are workspace-root-relative (mix verbs' paths under harness/).
      A refused declaration names the verb's allowed values — read it and
      re-declare. Long output comes back as head and tail plus an art:
      handle you can read. git.push is reserved (no force field exists in
      its shape; pushes gate to a person).
    """

    base =
      if introspection_tools?() do
        base
      else
        base
        |> String.replace(
          @daemon_bullet,
          "- (the Ash introspection tools are withheld for this run.)\n"
        )
        |> String.replace(
          "    When a question is about a resource's schema or state, answer it with\n    ash_describe rather than re-reading source files: it is more direct\n    and keeps your token history small.\n",
          ""
        )
      end

    if Harness.Action.Catalog.published?(),
      do: String.replace(base, shell_bullet, run_bullet),
      else: base
  end
end
