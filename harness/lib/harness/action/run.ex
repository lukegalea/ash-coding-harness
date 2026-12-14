defmodule Harness.Action.Run do
  @moduledoc """
  The ONE intent-level shell tool: the model declares
  `{verb, params}`; the catalog validates and gates, the pure composer
  builds the invocation string, ShellGuard still fences it, and execution
  keeps the kit shell's discipline — the persistent cwd, capped output
  with the full output as an `art:` handle, the timeout ceiling. The
  ADMISSION is the catalog's declaration (types, allowed values, effect
  class, policy lane), in place of the raw shell tool's string
  allow-list: that replacement is the slice's point, and it is what
  legalizes the census's refused-but-needed shapes (`git clean`,
  `mix run -e`) as typed verbs under policy.

  Order of the seams, and why each stays where it is:

    1. `Catalog.fetch/1` + `Catalog.validate/2` — the declaration is the
       contract; a refused declaration is a teaching error that names the
       allowed values (the apply_edit pattern: 6/6 self-corrected).
    2. `Catalog.authorize/3` — the mission scope gates the effect classes:
       the reserved lane is never auto-approved, and effect verbs act
       inside the mission's write scope when a mission exists.
    3. `Catalog.compose/2` — PURE: the same intent yields the same string.
    4. `ShellGuard.check/2` — the post-hoc fence is unchanged, now as
       defense in depth behind the declaration rather than the only gate.
    5. the shell execution discipline — the kit's runner and output
       cap/art conventions, unchanged.

  The kit shell's persistent cwd is pinned by the verb's class (mix verbs
  compose into the workspace's `harness/` app, git and fs verbs at the
  root), so a declaration's paths are always workspace-root-relative —
  one convention, the file tools'.

  The decision lands on the intent surface: one `Harness.Intent.Record`
  row at decision_point `action.catalog` per `run` call (mechanism = the
  verb, kind = the verb's effect class, subject = the composed command),
  projected from the journaled tool-call shape exactly like
  `apply_edit`'s — past and future corpora replay through one reader.
  """

  alias AshAgentTools.Kit
  alias Harness.Action.Catalog
  alias Harness.Intent.Record
  alias Harness.Tools.ShellGuard

  @app_dir "harness"

  # The kit shell's output discipline, kept identical: head/tail cap with
  # the full output as an `art:` handle, the line clip, the timeout ceiling.
  @head 40
  @tail 120
  @line_chars 1000
  @default_timeout 600
  @max_timeout 1800

  @doc """
  The `timeout` of the shell tools, in seconds: `{default, ceiling}`. The kit's shell has the same
  pair (`AshAgentTools.Kit.Shell`); `Harness.Lint.ToolCeilingTest` holds both to what they run.
  """
  @spec timeout_bounds() :: {pos_integer(), pos_integer()}
  def timeout_bounds, do: {@default_timeout, @max_timeout}

  @doc """
  Runs one `run` call against the workspace at `root`.

  `args` is the dispatched argument map (string keys): `"verb"`, `"params"`,
  `"timeout"`, and (injected by the dispatcher, never model-visible)
  `"__run_id"` for the mission-scope resolution. `opts[:scope]` overrides
  the resolved mission write scope (tests, and callers that already hold
  the scope).

  Returns the kit shell's result payload annotated with the verb, the
  effect class and the exit's meaning — or `{:error, {:run_contract,
  message}}` whose message teaches the contract.
  """
  @spec run(String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def run(root, args, opts \\ []) do
    run_id = opts[:run_id] || args["__run_id"]
    args = Map.delete(args, "__run_id")

    scope =
      if Keyword.has_key?(opts, :scope) do
        opts[:scope]
      else
        mission_scope(run_id)
      end

    with {:ok, decl, command, aliased} <- decide(args, scope) do
      execute(root, decl, command, args["timeout"])
      |> echo_aliases(aliased)
    end
  end

  # Fetch → read the declared aliases → validate → gate → compose. A refusal anywhere is a
  # teaching error. The aliases come BEFORE validation: the renamed params meet every type, range,
  # path rule and policy gate as if the model had sent the canonical name (`Catalog.normalize/2`).
  defp decide(args, scope) do
    with {:ok, decl} <- contract(Catalog.fetch(args["verb"])),
         {params, aliased} = Catalog.normalize(decl, args["params"] || %{}),
         {:ok, clean} <- contract(Catalog.validate(decl, params)),
         :ok <- contract(Catalog.authorize(decl, clean, scope)),
         {:ok, command} <- Catalog.compose(decl, clean) do
      {:ok, decl, command, aliased}
    end
  end

  # The result says when a declared alias was applied, so the journal can count it.
  defp echo_aliases({:ok, payload}, [_ | _] = aliased),
    do: {:ok, Map.put(payload, :aliased, aliased)}

  defp echo_aliases(result, _aliased), do: result

  defp contract(:ok), do: :ok
  defp contract({:ok, value}), do: {:ok, value}
  defp contract({:error, message}), do: {:error, {:run_contract, message}}

  # Pin the working directory to the verb's class, then the fence, then
  # the execution. The pin is what keeps ShellGuard's confinement check
  # and the execution in the same directory.
  #
  # The admission here is the CATALOG: the declaration (types, allowed
  # values, effect class, lane) decides, in place of the raw shell tool's
  # string allow-list — that replacement is this slice's point. What is
  # kept unchanged is the fence (ShellGuard still runs on the composed
  # string) and the execution discipline (the kit's cwd, capped output
  # with the full output as an `art:` handle, the timeout ceiling), so a
  # `run` result reads exactly like a `shell` result.
  defp execute(root, decl, command, timeout) do
    # The composer's leading NAME=value words (mix.migrate's MIX_ENV) become the
    # process environment; the fence and the shell see the command without them.
    {env, bare} = Catalog.split_env(command)

    with :ok <- pin_cwd(root, decl.cwd),
         :ok <- ShellGuard.check(root, bare) do
      shell_exec(root, command, bare, env, timeout)
      |> annotate(decl)
    end
  end

  defp pin_cwd(root, :root) do
    write_cwd(root, ".")
  end

  defp pin_cwd(root, :app) do
    case Kit.resolve(root, @app_dir) do
      {:ok, abs, rel} when is_binary(abs) ->
        if File.dir?(abs) do
          write_cwd(root, rel)
        else
          {:error,
           {:run_contract,
            "the mix verbs compose into the workspace's #{@app_dir}/ app, but it is not a directory here"}}
        end

      _ ->
        {:error,
         {:run_contract,
          "the mix verbs compose into the workspace's #{@app_dir}/ app — this workspace has none. " <>
            "Declare the paths the way the workspace is laid out, or use the shell fallback."}}
    end
  end

  defp write_cwd(root, rel) do
    file = Path.join(Kit.state_dir(root, "shell"), "cwd")
    File.write!(file, if(rel == "", do: ".", else: rel))
    :ok
  end

  # The kit shell's execution semantics over the composed command. The
  # argv is re-quoted word by word (Kit.shq) and run through the same
  # `Kit.sh` runner the kit's own shell uses; nothing here changes the
  # raw `shell` tool.
  defp shell_exec(root, command, bare, env, timeout) do
    timeout = (timeout || @default_timeout) |> min(@max_timeout) |> max(1)
    cwd_rel = current_cwd(root)
    cwd = Path.join(Path.expand(root), cwd_rel)

    words =
      case OptionParser.split(bare) do
        argv when is_list(argv) -> Enum.map_join(argv, " ", &Kit.shq/1)
        _ -> raise ArgumentError, "could not parse the command"
      end

    {code, out} = Kit.sh(cwd, words, timeout, env)

    lines = String.split(out, "\n")
    lines = if List.last(lines) == "", do: Enum.drop(lines, -1), else: lines
    total = length(lines)

    base = %{command: command, cwd: cwd_rel, exit_status: code, timed_out: code == 124}

    if total <= @head + @tail and Enum.all?(lines, &(String.length(&1) <= @line_chars)) do
      {:ok, Map.put(base, :output, Enum.join(lines, "\n"))}
    else
      id = artifact(root, out)
      elided = max(total - @head - @tail, 0)

      shown =
        if(elided > 0,
          do:
            Enum.take(lines, @head) ++
              ["… [#{elided} lines elided; full output: read art:#{id}]"] ++
              Enum.take(lines, -@tail),
          else: lines
        )
        |> Enum.map(&clip/1)

      {:ok,
       Map.merge(base, %{
         output: Enum.join(shown, "\n"),
         truncated: true,
         total_lines: total,
         art: "art:" <> id
       })}
    end
  rescue
    _ -> {:error, {:shell_syntax, "could not parse the command"}}
  end

  # The kit shell's persistent cwd (pinned by pin_cwd before this runs).
  defp current_cwd(root) do
    case File.read(Path.join(Kit.state_dir(root, "shell"), "cwd")) do
      {:ok, text} -> String.trim(text)
      _ -> "."
    end
  end

  defp clip(line) do
    if String.length(line) > @line_chars,
      do: String.slice(line, 0, @line_chars) <> " …[cut]",
      else: line
  end

  # The kit's artifact convention: `art:<id>` under .harness/art, readable
  # with the kit's read tool.
  defp artifact(root, out) do
    id =
      "sh-" <>
        (:crypto.hash(:sha256, [out, Integer.to_string(System.unique_integer())])
         |> Base.encode16(case: :lower)
         |> binary_part(0, 12))

    File.write!(Path.join(Kit.state_dir(root, "art"), id <> ".log"), out)
    id
  end

  # The payload keeps the kit shell's shape (command, cwd, exit_status,
  # output, art handle) and adds the decision's own fields.
  defp annotate({:ok, payload}, decl) do
    payload =
      payload
      |> Map.put(:verb, decl.name)
      |> Map.put(:effect_class, Atom.to_string(decl.kind))

    meaning = decl.exit_meanings[payload[:exit_status]]

    {:ok, if(meaning, do: Map.put(payload, :meaning, meaning), else: payload)}
  end

  defp annotate(other, _decl), do: other

  # The run's mission write scope, resolved best-effort: a run with no
  # mission (the bench's plain arms) leaves the workspace as the scope; a
  # lookup failure never fails the decision it would gate.
  defp mission_scope(nil), do: nil

  defp mission_scope(run_id) when is_binary(run_id) do
    with {:ok, %{rows: [[mission_id]]}} <-
           Harness.Repo.query(
             "select mission_id from runs where id = $1::uuid and mission_id is not null",
             [run_id]
           ) do
      write_scope(mission_id)
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  # The mission's write scope from the catalogue item: %{"write_paths" => ...}
  # when the entry declares any, else nil (the workspace is the scope).
  defp write_scope(mission_id) do
    case catalogue_item(mission_id) do
      {:ok, item} ->
        case item[:write_scope] do
          %{"paths" => paths} when is_list(paths) and paths != [] -> %{"write_paths" => paths}
          _ -> nil
        end

      _ ->
        nil
    end
  rescue
    _ -> nil
  end

  defp catalogue_item(mission_id) do
    # The harness's own read (the gate is the harness's decision, not the
    # model's): the owner actor, as everywhere the harness reads its
    # run state.
    case Ash.get(Harness.Execution.Mission, mission_id,
           actor: Harness.Execution.Identity.owner_actor(),
           not_found_error?: false
         ) do
      {:ok, mission} -> Harness.Mission.Catalogue.item(mission.goal_item)
      _ -> :error
    end
  rescue
    _ -> :error
  end

  # --- the intent row ---------------------------------------------------------

  @doc """
  The intent record for one `run` call, projected from the same journaled
  shape the replay reads (`Harness.Intent.Record.from_tool_call/1`) — one
  row per call: `action.catalog` when the verb was decided, and
  `discretion.fallback` when the declaration was refused (the model
  re-decides, as with an apply_edit route rejection). Best-effort: a
  record failure never fails the decision it records.
  """
  @spec record(String.t() | nil, map(), String.t()) :: :ok
  def record(run_id, args, result) do
    run_id &&
      %{"tool" => "run", "run_id" => run_id, "args" => encode(args), "result" => result}
      |> Record.from_tool_call()
      |> case do
        nil -> :ok
        record -> Record.emit(record)
      end

    :ok
  rescue
    _ -> :ok
  end

  defp encode(nil), do: %{}
  defp encode(%{} = m) when is_map(m), do: Jason.encode!(m)
  defp encode(other), do: Jason.encode!(other)
end
