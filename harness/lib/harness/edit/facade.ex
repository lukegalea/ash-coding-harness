defmodule Harness.Edit.Facade do
  @moduledoc """
  The `ash_edit` tool: a semantic DSL-entity edit of the workspace, with
  the vendor's digest handshake and compile gate.

  `ash_edit` is NOT a daemon tool — the harness runs the vendor's
  `mix ash_agent.edit` task (a compile-only boot) in the workspace's
  worktree as a spawned process. The flow:

    1. dry-run the edit (the task is dry-run by default) — capture the
       file's `current_digest` and the planned diff;
    2. if the dry run is clean, apply with `--write --expected-digest
       <current_digest>` — a stale digest is refused by the vendor (no
       write happens), a failed post-edit gate reverts the file;
    3. on a successful apply, tell the daemon to `ash_reload` (its
       `--no-watch` boot cannot see the change otherwise).

  Returns `{:ok, report_map}` (JSON-ready) or `{:error, reason}`.
  """

  alias Harness.Daemons.Pool
  alias Harness.Mission.PathScope

  @timeout 15 * 60 * 1000
  @grace_s 30
  @ops ["replace", "create", "insert-before", "insert-after", "delete"]

  @doc """
  What bounds an `ash_edit` call: `{seconds, grace}`, the `timeout -k <grace> <seconds>` the mix
  task is started under (`Harness.Execution.InvocationLease` derives the invocation's lease from it).
  """
  @spec budget() :: {pos_integer(), pos_integer()}
  def budget, do: {div(@timeout, 1000), @grace_s}

  # The model's JSON gives string keys; the harness sometimes hands atom keys.
  defp fetch(args, key) when is_map(args) do
    Map.get(args, key) || Map.get(args, String.to_existing_atom(key))
  rescue
    _ -> Map.get(args, key)
  end

  @doc """
  Edits one DSL entity of the workspace.

  `args` (string or atom keys): `name_path` (required, e.g.
  `"Harness.Note/attributes/priority"`), `op` (replace|create|
  insert-before|insert-after|delete; default `replace`), `body` (the
  entity's source text; required except for `delete`), `anchor` +
  `position` (optional, for create/inserts).
  """
  def edit(workspace_path, args) do
    name_path = fetch(args, "name_path")

    with {:ok, app_dir} <- app_dir(workspace_path) do
      cond do
        is_nil(name_path) or name_path == "" ->
          {:error, {:missing_arguments, ["name_path"]}}

        op = fetch(args, "op") || "replace" ->
          if op in @ops do
            closed? = is_map(args) and args["__closed_view"] in [true, "closed", :closed]
            run(workspace_path, app_dir, name_path, op, args, closed?)
          else
            {:error, {:invalid_op, op, "valid ops: #{Enum.join(@ops, ", ")}"}}
          end
      end
    end
  end

  # The Mix project the edit task runs in: `harness/` in the harness
  # checkout, or the repository root in a candidate. No Mix project is a
  # sentence, not a failed spawn (which in a closed view is a chdir error).
  defp app_dir(workspace_path) do
    candidates = [Path.join(workspace_path, "harness"), workspace_path]

    case Enum.find(candidates, &File.regular?(Path.join(&1, "mix.exs"))) do
      nil ->
        {:error,
         {:edit_unavailable,
          "the edit tool needs a Mix project (mix.exs) in the workspace root or harness/; none was found"}}

      dir ->
        {:ok, dir}
    end
  end

  defp run(workspace_path, app_dir, name_path, op, args, closed?) do
    body = if op == "delete", do: nil, else: fetch(args, "body")

    cond do
      is_nil(body) ->
        {:error, {:missing_arguments, ["body"]}}

      true ->
        with {:ok, 0, dry} <-
               task(workspace_path, app_dir, [op, name_path], body, closed?, anchor: args),
             :ok <- dry_clean?(dry),
             :ok <-
               in_scope(workspace_path, app_dir, dry["file"], fetch(args, "__write_scope")),
             {:ok, 0, applied} <-
               task(
                 workspace_path,
                 app_dir,
                 [op, name_path],
                 body,
                 closed?,
                 write: true,
                 expected_digest: dry["current_digest"],
                 anchor: args
               ),
             reload = reload(workspace_path, closed?) do
          {:ok, Map.merge(applied, %{reload: reload})}
        else
          # Every failure branch is a structured tool error; nothing else
          # may escape `run/4` into the dispatch.
          {:error, reason} -> {:error, reason}
          other -> {:error, {:edit_failed, inspect(other)}}
        end
    end
  end

  # The entity's file is known once the dry run has found it: relative to the app, or
  # absolute. A report that names none is refused under a scope.
  defp in_scope(_workspace, _app, _file, nil), do: :ok

  defp in_scope(workspace, app, file, scope) when is_binary(file) do
    case AshAgentTools.Kit.resolve(workspace, Path.expand(file, app)) do
      {:ok, _absolute, path} -> PathScope.check(scope, [path])
      {:error, _reason} -> PathScope.check(scope, [file])
    end
  end

  defp in_scope(_workspace, _app, _file, scope), do: PathScope.check(scope, ["ash_edit"])

  # A dry run whose report carries an error is not a clean plan:
  # surface its diagnostics, make no write.
  defp dry_clean?(%{"is_error?" => true} = report), do: {:error, {:dry_run_rejected, report}}
  defp dry_clean?(%{"error" => error} = report), do: {:error, {:dry_run_rejected, error, report}}
  defp dry_clean?(%{"current_digest" => digest}) when is_binary(digest), do: :ok
  defp dry_clean?(report), do: {:error, {:dry_run_incomplete, report}}

  # A successful apply leaves the worktree compiled; the daemon's
  # --no-watch boot cannot see it, so reload through the daemon. If the
  # daemon is not (yet) running, note it — the next tool call boots it.
  defp reload(_workspace_path, true) do
    {:daemon_refused, "the workspace daemon cannot run in a closed child view"}
  end

  defp reload(workspace_path, false) do
    case Pool.ensure_running(workspace_path) do
      {:ok, port} ->
        case Harness.Mcp.Client.call(port, "ash_reload", %{}) do
          {:ok, _} -> :reloaded
          {:error, reason} -> {:reload_failed, reason}
        end

      {:error, reason} ->
        {:daemon_not_running, reason}
    end
  end

  # --- the task invocation ------------------------------------------------

  # Runs `mix ash_agent.edit ...` in the worktree's harness directory.
  # stdout is pure JSON (the task's contract, always: on an error the task
  # prints its report with `is_error?: true` and exits 1). stderr is kept
  # apart, reduced to the diagnostics that are not the tree's baseline
  # (`Harness.Edit.Diagnostics`), and attached as `diagnostics` when any
  # remain. Note: with stderr merged, a rejected edit came back as
  # a tail of vendor warnings and the task's JSON error was cut off.
  # The body goes to the task on stdin (`--body-file -`): a DSL body is
  # arbitrary text and a file spares the argv of quoting traps.
  defp task(workspace_path, app_dir, positional, body, closed?, opts) do
    mix = System.find_executable("mix")

    case mix do
      nil ->
        {:error, :mix_not_found}

      mix ->
        argv = ["ash_agent.edit" | Enum.map(positional, &to_string/1)] ++ flags(body, opts)

        case spawn_with_body(mix, argv, body, workspace_path, app_dir, closed?) do
          {:ok, code, stdout, stderr} ->
            interpret(code, stdout, Harness.Edit.Diagnostics.new_only(stderr))

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  @doc false
  # Public for tests: a task run's exit code, stdout and non-baseline
  # diagnostics, as the facade's result.
  #
  # A non-zero exit is a *failure of the edit*. Never leak
  # `{:ok, code, output}` upward: the callers' `with {:ok, 0, _}` guards
  # would pass the raw tuple through and crash the dispatch with a
  # CaseClauseError (recorded by the vendor as outcome_unknown, parking the
  # run until its deadline).
  def interpret(code, stdout, diagnostics) do
    decoded =
      case Jason.decode(String.trim(stdout)) do
        {:ok, %{} = report} -> {:json, with_diagnostics(report, diagnostics)}
        _ -> :not_json
      end

    case {code, decoded} do
      {0, {:json, report}} ->
        {:ok, 0, report}

      {0, :not_json} ->
        {:ok, 0, with_diagnostics(%{"raw" => tail(stdout)}, diagnostics)}

      {_code, {:json, report}} ->
        {:error, {:edit_rejected, report}}

      {code, :not_json} ->
        {:error,
         {:nonzero_exit, code, with_diagnostics(%{"stdout" => tail(stdout)}, diagnostics)}}
    end
  end

  defp with_diagnostics(report, ""), do: report

  defp with_diagnostics(report, diagnostics),
    do: Map.put(report, "diagnostics", tail(diagnostics))

  defp flags(body, opts) do
    flags =
      case body do
        nil -> []
        _text -> ["--body-file", "-"]
      end

    flags =
      if Keyword.get(opts, :write) do
        flags ++ ["--write"]
      else
        flags
      end

    case Keyword.get(opts, :expected_digest) do
      nil ->
        flags

      digest ->
        flags ++ ["--expected-digest", digest]
    end
  end

  # The body rides on stdin, so the spawned program is a shell that cats
  # the body file into mix; without a body, mix runs directly.
  # `System.cmd` is the only shell primitive that works in this Erlang
  # build (the classic `:spawn` port spec raises a badarg), and it is
  # blocking, so the 15-minute cap is a shell `timeout`.
  defp spawn_with_body(mix, argv, body, workspace_path, cwd, closed?) do
    argv_str = Enum.join(Enum.map(argv, &quote_shell/1), " ")

    inner =
      case body do
        nil ->
          quote_shell(mix) <> " " <> argv_str

        _text when closed? ->
          "printf '%s' #{quote_shell(body)} | " <> quote_shell(mix) <> " " <> argv_str

        _text ->
          file = body_file(body)

          "cat #{quote_shell(file)} | " <> quote_shell(mix) <> " " <> argv_str
      end

    cd = if File.dir?(cwd), do: "cd #{quote_shell(cwd)} && ", else: ""

    err_file = Path.join("/tmp/harness_edit", "stderr_#{System.unique_integer([:positive])}.log")
    File.mkdir_p!("/tmp/harness_edit")

    full =
      cd <>
        "timeout -k #{@grace_s} #{div(@timeout, 1000)} sh -c #{quote_shell(inner)} 2>#{quote_shell(err_file)}"

    # A spawn failure (an `ErlangError` in this build) maps to code -1
    # with the message as output.
    result =
      try do
        {out, code} =
          System.cmd("/bin/sh", ["-c", full],
            env:
              Harness.Execution.ChildEnv.for_child(
                closed_view: closed?,
                worktree: if(closed?, do: workspace_path)
              )
          )

        {code, out}
      rescue
        e -> {-1, Exception.message(e)}
      catch
        kind, reason -> {-1, "#{kind}: #{inspect(reason)}"}
      end

    stderr =
      case File.read(err_file) do
        {:ok, text} -> text
        _ -> ""
      end

    File.rm(err_file)

    case result do
      {124, _out} -> {:error, :timeout}
      {-1, msg} -> {:error, {:spawn_failed, msg}}
      {code, out} -> {:ok, code, out, stderr}
    end
  end

  defp body_file(text) do
    File.mkdir_p!("/tmp/harness_edit")
    path = Path.join("/tmp/harness_edit", "body_#{System.unique_integer([:positive])}.ex")
    File.write!(path, text)
    path
  end

  defp quote_shell(word) do
    "'" <> String.replace(word, "'", "'\\''") <> "'"
  end

  # Diagnostics sit at the END of the CLI output (a worktree compile emits
  # its warnings first, errors last); keep the tail so the model can read
  # them without a 40 KB payload.
  defp tail(output, limit \\ 4_000) do
    size = byte_size(output)

    if size <= limit do
      output
    else
      part = :binary.part(output, size - limit, limit)
      "…(truncated)…" <> fix_utf8_head(part)
    end
  end

  # A byte cut can land mid-grapheme at the head of the slice; drop the
  # leading continuation bytes (10xxxxxx) so the tail stays valid UTF-8.
  defp fix_utf8_head(<<first, rest::binary>>) when first in 0x80..0xBF do
    fix_utf8_head(rest)
  end

  defp fix_utf8_head(bin), do: bin
end
