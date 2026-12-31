defmodule Harness.Tools.Kit do
  @moduledoc """
  The coding kit (engine slice 3.1) served on a mission workspace:
  `read`, `grep`, `glob`, `edit`, `write`, `shell`, `test` and
  `diagnostics`, plus the structured edits (slice 3.3):
  `edit_symbol`, `edit_section`, `edit_json` and `rewrite`. Tool-level
  parity with omp's read/edit/write/bash/grep/glob, plus a parsed test
  report and a touched-files compile baseline.

  The implementations are `AshAgentTools.Kit` (pure functions over an
  explicit root) and, for the structured edits, `Harness.Edit` (this
  repository's modules: symbol spans, Markdown heading trees, JSON
  pointers, `ExAST` codemods, and the format/compile gate behind them).
  This module maps a tool call's arguments onto them with the workspace's
  settings: the Mix project lives in `harness/`, and `test` is
  `Harness.Tools.Local.run_tests/2` (the `TestReport` parse).
  The governed declarations (effects, the model-facing tool schema) are on
  `Harness.ToolCall`.
  """

  alias AshAgentTools.Kit
  alias Harness.Edit
  alias Harness.Edit.PathLedger
  alias Harness.Edit.Rebase
  alias Harness.Edit.Route
  alias Harness.Mission.PathScope
  alias Harness.Tools.Local
  alias Harness.Tools.ShellGuard

  # The app-relative path helpers: `Harness.Action.Run.app_dir/1` is the one resolver.
  defp app_rel(root) do
    case Harness.Action.Run.app_dir(root) do
      {:ok, rel} -> rel
      {:error, _teaching} -> "harness"
    end
  end

  @tools ~w(read grep glob edit apply_edit write shell run test diagnostics edit_symbol edit_section edit_json rewrite)

  @doc "The kit's tool names."
  def tools, do: @tools

  # The tools that change one file: each runs inside the path's lock, so the
  # read, the digest check and the write of one file are one critical section
  # (`Harness.Edit.PathLedger`). `rewrite` spans many files and is not one.
  @serialized ~w(edit apply_edit write edit_symbol edit_section edit_json)

  @doc """
  Runs kit tool `tool` with `args` (string keys) on the workspace at `root`.

  An edit of a file waits for earlier edits of the same file: the tool calls
  of one model turn run as concurrent jobs, and without the lock two of them
  could both pass the digest guard and the second write would silently drop
  the first (journal: five `ok` results from one digest, one survivor).
  """
  @spec execute(String.t(), String.t(), map()) :: {:ok, map()} | {:error, term()}
  def execute(root, tool, args) when tool in @serialized do
    if strict_refusal = Harness.Execution.StrictProfile.refusal(tool) do
      {:error, {:strict_profile, strict_refusal}}
    else
      case ledger_key(root, args) do
        nil ->
          run(root, tool, args)

        {_root, abs} = key ->
          PathLedger.with_lock(key, fn ->
            before = file_digest(abs)
            root |> run(tool, args) |> note_applied(before)
          end)
      end
    end
  end

  def execute(root, tool, args) do
    if strict_refusal = Harness.Execution.StrictProfile.refusal(tool) do
      {:error, {:strict_profile, strict_refusal}}
    else
      run(root, tool, args)
    end
  end

  # The digest of what the file held before the call, taken under the path's lock; nil when it
  # does not exist yet (a write that creates it).
  defp file_digest(abs) do
    case File.read(abs) do
      {:ok, text} -> Kit.digest(text)
      {:error, _} -> nil
    end
  end

  # An edit that was applied says so, out of band: `:__applied` carries the path and the file's
  # digest either side of the write to the caller that journals the call
  # (`Harness.ToolCall.Actions`), which takes it out again before the model sees the result. Like
  # `"__write_scope"` and `"__call"` it never reaches the model.
  defp note_applied({:ok, %{path: path, digest: after_digest} = payload}, before)
       when is_binary(path) and is_binary(after_digest) do
    {symbols, payload} = Map.pop(payload, :symbols)
    applied = %{path: path, before: before, after: after_digest}

    applied =
      if is_list(symbols), do: Map.put(applied, :symbols, symbols), else: applied

    {:ok, Map.put(payload, :__applied, applied)}
  end

  defp note_applied(outcome, _before), do: outcome

  defp run(root, "read", args),
    do:
      Kit.Read.read(root, arg(args, "path"),
        offset: arg(args, "offset"),
        limit: arg(args, "limit")
      )

  defp run(root, "grep", args) do
    Kit.Grep.grep(root, arg(args, "pattern"),
      path: arg(args, "path"),
      glob: arg(args, "glob"),
      ignore_case: arg(args, "ignore_case") == true,
      fixed: arg(args, "fixed") == true,
      offset: arg(args, "offset"),
      limit: arg(args, "limit")
    )
  end

  defp run(root, "glob", args),
    do: Kit.Glob.glob(root, arg(args, "pattern"), limit: arg(args, "limit"))

  defp run(root, "edit", args) do
    Kit.Edit.edit(root, arg(args, "path"), arg(args, "old_text"), arg(args, "new_text") || "",
      expected_digest: arg(args, "digest"),
      replace_all: arg(args, "replace_all") == true
    )
  end

  # The intent-level edit: the mechanism is picked here,
  # deterministically, by `Harness.Edit.Route` — never by the model. The
  # result is tagged with the chosen `mechanism` so the journaled tool
  # result records the router's distribution per run; a field the router
  # read under another name is recorded in `normalized`. A stale digest is
  # refused by the mechanism's own guard; the refusal's text is enriched with
  # the file's current digest (see `Route.stale_message/2`), except for a
  # *sibling* of an edit this run applied to the file in the same model turn
  # and nothing else: `Harness.Edit.Rebase` decides, and the call is applied
  # to the file as it stands, with the fresh digest, under the same lock
  # (`rebased_over` names the siblings it follows). `"__call"` is the
  # governed invocation's key (`run:<run>:<step>:<tool call>`), injected by
  # `Harness.ToolCall.Actions`; without it nothing is a sibling.
  defp run(root, "apply_edit", args) do
    {call, args} = Map.pop(args, "__call")

    case Route.pick(args) do
      {:ok, mechanism, tool, tool_args, normalized} ->
        key = ledger_key(root, args)
        call = parse_call(call)
        before = digest_before(root, tool_args, call)

        {outcome, before, over} =
          case run(root, tool, tool_args) do
            {:error, {:stale_file, _}} = stale ->
              rebase(root, args, key, {mechanism, tool, tool_args}, call, stale)

            outcome ->
              {outcome, before, []}
          end

        finish_edit(outcome, %{
          mechanism: mechanism,
          normalized: normalized,
          key: key,
          call: call,
          tool_args: tool_args,
          before: before,
          over: over
        })

      {:error, message} ->
        {:error, {:apply_edit_route, message}}
    end
  end

  defp run(root, "write", args),
    do:
      Kit.Edit.write(root, arg(args, "path"), arg(args, "content") || "",
        expected_digest: arg(args, "digest")
      )

  # The kit's shell takes absolute paths and `..` (the file tools do not): confine it first.
  defp run(root, "shell", args) do
    command = arg(args, "command")

    with :ok <- PathScope.check_command(args["__write_scope"], command),
         :ok <- ShellGuard.check(root, command) do
      closed? = closed_view?(root, args)

      Kit.Shell.run(root, command,
        timeout: arg(args, "timeout"),
        env:
          Harness.Execution.ChildEnv.for_child(
            closed_view: closed?,
            worktree: if(closed?, do: root)
          )
      )
    end
  end

  # The intent-level shell: the catalog validates, gates and
  # composes; the composed string re-enters the same shell path
  # (`Harness.Action.Run` fences it with ShellGuard too — defense in depth).
  defp run(root, "run", args), do: Harness.Action.Run.run(root, args)

  defp run(root, "test", args), do: Local.run_tests(root, args)

  # The workspace's Mix app, resolved as the `run` catalog's mix verbs resolve it: one
  # project at the root of a foreign task repository, `harness/` in the harness's own.
  defp run(root, "diagnostics", args) do
    closed? = closed_view?(root, args)

    Kit.Diagnostics.run(root,
      project: app_rel(root),
      env:
        Harness.Execution.ChildEnv.for_child(
          closed_view: closed?,
          worktree: if(closed?, do: root)
        )
    )
  end

  # Structured edits (engine 3.3).
  defp run(root, "edit_symbol", args) do
    closed? = closed_view?(root, args)

    Edit.Symbol.edit(root, arg(args, "path"), arg(args, "symbol"), arg(args, "new_source"),
      mode: arg(args, "mode"),
      expected_digest: arg(args, "digest"),
      closed_view: closed?,
      worktree: root
    )
  end

  defp run(root, "edit_section", args) do
    closed? = closed_view?(root, args)

    Edit.Markdown.edit_section(
      root,
      arg(args, "path"),
      arg(args, "heading"),
      arg(args, "content"),
      mode: arg(args, "mode"),
      expected_digest: arg(args, "digest"),
      closed_view: closed?,
      worktree: root
    )
  end

  defp run(root, "edit_json", args) do
    closed? = closed_view?(root, args)

    Edit.Json.edit(root, arg(args, "path"), arg(args, "operations"),
      schema: arg(args, "schema"),
      expected_digest: arg(args, "digest"),
      closed_view: closed?,
      worktree: root
    )
  end

  defp run(root, "rewrite", args) do
    closed? = closed_view?(root, args)

    opts =
      [
        paths:
          arg(args, "paths") ||
            [Path.join(app_rel(root), "lib/**/*.ex"), Path.join(app_rel(root), "test/**/*.exs")],
        dry_run: arg(args, "apply") != true,
        scope: args["__write_scope"],
        inside: arg(args, "inside"),
        not_inside: arg(args, "not_inside"),
        closed_view: closed?,
        worktree: root
      ]
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)

    Edit.Rewrite.rewrite(root, arg(args, "pattern"), arg(args, "replacement"), opts)
  end

  defp run(_root, tool, _args), do: {:error, {:unknown_tool, tool}}

  defp closed_view?(_root, args) do
    is_map(args) and args["__closed_view"] in [true, "closed", :closed]
  end

  # The mechanism's own digest guard refused `call`. When every rule of
  # `Harness.Edit.Rebase` holds it runs again against the file as it stands
  # (the guard still checks the fresh digest, under the same lock). An edit
  # that then fails to *resolve* its selector wrote nothing, and the refusal
  # stands as the model would have seen it; any other failure (a compile
  # error that reverted it) is the edit's own and is returned, marked.
  defp rebase(root, args, key, {mechanism, tool, tool_args}, call, stale) do
    with {_root, abs} <- key,
         {:ok, current} <- File.read(abs),
         {:rebase, %{digest: fresh, over: over}} <-
           Rebase.decide(mechanism, tool_args, call, current, PathLedger.applied(key)) do
      case run(root, tool, Map.put(tool_args, "digest", fresh)) do
        {:error, error} = failed ->
          if resolution_error?(error),
            do: {stale_refusal(root, args, stale), nil, []},
            else: {failed, fresh, over}

        outcome ->
          {outcome, fresh, over}
      end
    else
      _refused -> {stale_refusal(root, args, stale), nil, []}
    end
  end

  # What an edit that could not find its target reports (nothing was written).
  @resolution_errors [
    :symbol_not_found,
    :section_not_found,
    :ambiguous_section,
    :operation_failed,
    :no_match,
    :ambiguous
  ]

  defp resolution_error?(error) when is_tuple(error), do: elem(error, 0) in @resolution_errors
  defp resolution_error?(_error), do: false

  defp finish_edit({:ok, payload}, ctx) do
    record_applied(payload, ctx)
    payload = Map.put(payload, :mechanism, Atom.to_string(ctx.mechanism))

    payload =
      if ctx.over == [],
        do: payload,
        else: Map.merge(payload, %{rebased_over: ctx.over, digest_before: ctx.before})

    {:ok,
     if(ctx.normalized == [], do: payload, else: Map.put(payload, :normalized, ctx.normalized))}
  end

  defp finish_edit({:error, {:symbol_not_found, symbol, suggestions}}, _ctx),
    do: {:error, {:symbol_not_found, Route.not_found_message(symbol, suggestions)}}

  defp finish_edit({:error, error}, %{over: [_ | _] = over}),
    do: {:error, note_rebase(error, over)}

  defp finish_edit(other, _ctx), do: other

  # A rebased edit that then failed on its own: the journal says so.
  defp note_rebase({:edit_rejected, %{} = report}, over),
    do: {:edit_rejected, Map.put(report, "rebased_over", over)}

  defp note_rebase({kind, detail}, over) when is_atom(kind) and is_binary(detail),
    do:
      {kind,
       detail <> " (the digest was rebased over #{Enum.join(over, ", ")}; nothing was written)"}

  defp note_rebase(error, _over), do: error

  # What the run applied: the digests either side of the write, under the lock.
  defp record_applied(%{digest: after_digest}, %{
         key: key,
         call: %{run: run, step: step, id: id},
         before: before,
         mechanism: mechanism,
         tool_args: tool_args
       })
       when is_tuple(key) and is_binary(before) and is_binary(after_digest) do
    PathLedger.record(key, %{
      run: run,
      step: step,
      call: id,
      before: before,
      after: after_digest,
      selector: Rebase.selector(mechanism, tool_args)
    })
  end

  defp record_applied(_payload, _ctx), do: :ok

  # The file's digest before the call: the digest the model passed (the
  # mechanism's guard checks it under the lock) or, with none, the file's.
  defp digest_before(_root, _args, nil), do: nil

  defp digest_before(root, args, _call) do
    case arg(args, "digest") do
      digest when is_binary(digest) and digest != "" ->
        digest

      _none ->
        with path when is_binary(path) <- arg(args, "path"),
             {:ok, abs, _rel} <- Kit.resolve_for_write(root, path),
             {:ok, text} <- File.read(abs) do
          Kit.digest(text)
        else
          _unreadable -> nil
        end
    end
  end

  # `run:<run id>:<step seq>:<tool call id>` (`AshAgent.Run.Stepper.invocation_key/3`).
  defp parse_call("run:" <> rest) do
    with [run, step, id] <- String.split(rest, ":", parts: 3),
         {step, ""} <- Integer.parse(step) do
      %{run: run, step: step, id: id}
    else
      _ -> nil
    end
  end

  defp parse_call(_), do: nil

  # The lock and ledger key of a call: the workspace and the file's absolute
  # path, or nil when the path does not resolve (the tool then says why).
  defp ledger_key(root, args) do
    with path when is_binary(path) <- arg(args, "path"),
         {:ok, abs, _rel} <- Kit.resolve_for_write(root, path) do
      {Path.expand(root), abs}
    else
      _unresolvable -> nil
    end
  end

  # The guard already refused: re-read the file only to say what it is now.
  defp stale_refusal(root, args, stale) do
    with path when is_binary(path) <- arg(args, "path"),
         {:ok, abs, _rel} <- Kit.resolve_for_write(root, path),
         {:ok, current} <- File.read(abs) do
      {:error, {:stale_file, Route.stale_message(args, current)}}
    else
      _unreadable -> stale
    end
  end

  # `Harness.ToolCall.Actions` stringifies argument keys before dispatch.
  defp arg(args, key), do: Map.get(args, key)
end
