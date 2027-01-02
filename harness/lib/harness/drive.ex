defmodule Harness.Drive do
  @moduledoc """
  Driving the harness from outside: hand it a task, follow the run, read what it did, decide.

  One module, one function per verb, each returning plain data (maps of strings, numbers and
  atoms that encode as JSON). A CLI, a front end and an orchestrating agent's skill all call
  these; none of them touches a table.

  | Verb | Does |
  |---|---|
  | `submit/2` | validates a task (`Harness.Drive.Task`), defines and approves its mission, starts the run |
  | `status/1` | where the run is: `status` and a closed `blocked_on` (`blocked_on_values/0`) |
  | `events/2` | the run's tool calls after a cursor; a caller polls with the `cursor` it was given |
  | `diff/1` | what the run changed, as a patch with its digest |
  | `verdict/1` | the done-condition's verdict per criterion, the run's final `answer`, how the run ended, cost against the envelope |
  | `decide/3` | a person's decision on a run waiting for review: accept (bound to the diff digest), reject, repair |
  | `cancel/1` | cancel a run that has not finished |
  | `release/1` | remove a finished task's checkout; the branch stays when it holds an accepted change |

  The record is the rows. Nothing here keeps state; a caller that lost its cursor reads again.

  ## Who may do what

  Every verb acts as the owner (`Harness.Execution.Identity.owner_actor/0`), the one person this
  host knows. The runtime chooses the model (`HARNESS_MODEL_KEY`, a cloud model only with its
  approval variable, checked when the runtime boots); a task cannot pick one, and one that names a
  model the runtime does not run is refused.

  A task names a repository (`repo:`) or an existing workspace. A repository gets its own git
  worktree on a branch `harness/<key>` (`Harness.Drive.Checkout`); its own branches and working
  tree are never touched. `decide(:accept)` is bound to the diff digest the person read, completes
  the run and commits that diff to the task's branch, for the person to merge; it applies it to
  nothing else.
  """

  require Ash.Query

  alias Harness.Drive.{
    AcceptanceSignature,
    Checkout,
    Closure,
    Contract,
    Data,
    Diff,
    Formatting,
    Integration,
    Setup,
    StartingCheck,
    Task
  }

  alias Harness.Execution.{AgentVersion, Identity, Roles, Run, RunMission, RunReadings}
  alias Harness.Mission.{Catalogue, Missions, Workspace}
  alias Harness.Model.Registry

  @blocked_on ~w(review approval limit model_unavailable deadline stuck none)

  @doc """
  The `blocked_on` values `status/1` reports: `review` (a person decides the result), `approval`
  (a person approves a tool call), `limit` (an envelope meter is spent; a person extends it),
  `model_unavailable` (the run failed because the model could not be reached),
  `deadline` (the run's time ran out), `stuck` (the run met the same failing result or write-scope
  refusal again and again and was parked: fix the cause and `resume/2` it with a note; one that ran
  out of parks, `failed`, is carried on with `continue/2`)
  and `none` (nothing waits on a person).
  """
  @spec blocked_on_values() :: [String.t()]
  def blocked_on_values, do: @blocked_on

  # --- submit -----------------------------------------------------------------------------

  @doc """
  Submit a task (a `Harness.Drive.Task`, or the text of a task file) to run in `opts[:repo]` (a
  repository's top level; the run gets its own checkout of it, cut from `opts[:base]`, default
  `HEAD`) or in `opts[:workspace]` (a ready workspace's id).
  `{:ok, %{run_id:, mission_id:, workspace_id:, branch:}}` or `{:error, reasons}`.

  Options: `:agent` (default `"coder"`), `:envelope` (overrides of the task's envelope),
  `:key` (the task's name; default unique), `:data` (the directory a task's `data:` is staged
  from, into a new checkout), `:delegate_to` (a list of agent keys a role mission may delegate
  to; each is admitted at its latest published version, and an unknown key refuses before an
  approval exists — a planner run names the coder, the reviewer and the verifier here).

  A task's `base` is the checkout's base unless `:base` names another, which is refused. A task
  with `data` is refused unless its data is staged, ignored by git, outside the scope and has the
  task's digest; its `setup` then runs in the checkout, and a setup that fails, runs out of time or
  leaves a change git does not ignore is refused. A refused task leaves no checkout behind.
  """
  @spec submit(String.t() | Task.t(), keyword()) :: {:ok, map()} | {:error, [String.t()]}
  def submit(task, opts) do
    actor = Identity.owner_actor()
    key = Keyword.get(opts, :key) || Checkout.new_key()

    with {:ok, task} <- parse(task),
         :ok <- check_model(task),
         :ok <- check_env(task),
         :ok <- check_closed_view(task, opts),
         {:ok, opts} <- check_base(task, opts),
         :ok <- check_data_given(task, opts),
         {:ok, opts} <- check_variables(task, opts),
         {:ok, workspace, checkout} <- workspace(opts, key, actor) do
      item = Task.to_item(task, key)

      mission_opts =
        [
          agent: Keyword.get(opts, :agent, "coder"),
          subject_type: "Harness.Mission.Workspace",
          subject_id: workspace.id
        ] ++
          Keyword.take(opts, [:delegate_to]) ++ Keyword.get(opts, :envelope, [])

      with :ok <- prepare(task, workspace, opts),
           variables =
             opts
             |> Keyword.get(:variables, %{})
             |> Harness.Loop.CallsLeft.record()
             |> Harness.Execution.ClosedChildView.record(),
           starting_check =
             StartingCheck.run(task, workspace,
               closed_view:
                 Harness.Execution.ClosedChildView.view_for_variables(variables) == "closed"
             ),
           :ok <- check_starting_check(task, starting_check),
           variables = StartingCheck.record(variables, starting_check),
           {:ok, mission} <- Missions.define_and_approve_item(item, mission_opts),
           {:ok, run} <- start(mission, task, workspace, key, actor, variables) do
        {:ok,
         %{
           run_id: run.id,
           mission_id: mission.id,
           workspace_id: workspace.id,
           branch: workspace.branch
         }}
      else
        {:error, reason} ->
          if checkout, do: discard(workspace, checkout)
          {:error, [format(reason)]}
      end
    end
  end

  # A visible check that already passes on the starting tree cannot show that the
  # change works; refuse before any model call unless the task says it is a
  # documentation or refactoring change and gives a reason.
  defp check_starting_check(task, %{"result" => "passed"}) do
    case Map.get(task, :check_already_passes) do
      %{kind: kind, reason: reason}
      when kind in ["documentation", "refactoring"] and is_binary(reason) and reason != "" ->
        :ok

      _ ->
        {:error, StartingCheck.passed_message()}
    end
  end

  defp check_starting_check(_task, _starting_check), do: :ok

  defp parse(%{goal: _} = task), do: {:ok, task}

  defp parse(text) when is_binary(text), do: Task.parse(text)

  # A run whose agent's instructions name `{{variables}}` starts only with a
  # value for each (the vendor's own rule, checked here first so a missing name
  # is refused BEFORE the worktree and the mission are made). The caller gives
  # them in `variables:` (a string-keyed map); `goal` defaults to the task's
  # own goal, and nothing else is derived — a reviewer told only a title
  # reviews nothing. The set of names is the published version's instructions.
  defp check_variables(task, opts) do
    variables = Keyword.get(opts, :variables, %{})

    cond do
      not is_map(variables) or Enum.any?(Map.keys(variables), &(not is_binary(&1))) ->
        {:error, ["variables must be a map with string keys (got #{inspect(variables)})"]}

      true ->
        key = Keyword.get(opts, :agent, "coder")

        case latest_instructions(key, Keyword.get(opts, :envelope, [])) do
          nil ->
            # No published version exists: the vendor refuses the start with
            # its own message about the agent; nothing to check here.
            {:ok, Keyword.put(opts, :variables, variables)}

          instructions ->
            names = AshAgent.AgentVersion.Definition.variables(instructions)

            values =
              if "goal" in names do
                Map.put_new(variables, "goal", task.goal)
              else
                variables
              end

            case AshAgent.AgentVersion.Definition.missing_variables(instructions, values) do
              [] ->
                {:ok, Keyword.put(opts, :variables, values)}

              missing ->
                {:error,
                 [
                   "the agent #{key} needs variables with no value: " <>
                     Enum.join(missing, ", ") <>
                     " — give them as variables: %{" <>
                     Enum.map_join(missing, ", ", &"#{inspect(&1)} => ...") <>
                     "} (goal defaults to the task's goal, nothing else is derived)"
                 ]}
            end
        end
    end
  end

  defp latest_instructions(key, _envelope) do
    AgentVersion
    |> Ash.Query.for_read(:latest_published, %{key: key})
    |> Ash.read_one(authorize?: false)
    |> case do
      {:ok, %{instructions: instructions}} -> instructions
      _ -> nil
    end
  end

  defp check_model(%{model: nil}), do: :ok

  defp check_model(%{model: model}) do
    case Registry.active() do
      ^model ->
        :ok

      nil ->
        {:error, ["the task names model #{inspect(model)}; the runtime runs none by key"]}

      active ->
        {:error, ["the task names model #{inspect(model)}; the runtime runs #{inspect(active)}"]}
    end
  end

  defp check_base(task, opts) do
    case {Map.get(task, :base), Keyword.get(opts, :base), Keyword.get(opts, :workspace)} do
      {nil, _given, _workspace} ->
        {:ok, opts}

      {base, _given, workspace} when is_binary(workspace) ->
        {:error, ["the task names base #{inspect(base)}; a workspace has its own base"]}

      {base, nil, nil} ->
        {:ok, Keyword.put(opts, :base, base)}

      {base, base, nil} ->
        {:ok, opts}

      {base, given, nil} ->
        {:error, ["the task names base #{inspect(base)}; submit was given #{inspect(given)}"]}
    end
  end

  defp check_data_given(task, opts) do
    case {Map.get(task, :data), Keyword.get(opts, :data), Keyword.get(opts, :workspace)} do
      {nil, nil, _workspace} ->
        :ok

      {nil, _dir, _workspace} ->
        {:error, ["submit was given data, but the task declares no data"]}

      {_data, dir, workspace} when is_binary(dir) and is_binary(workspace) ->
        {:error, ["data is staged only into a new checkout (repo:), not into a workspace"]}

      {%{path: path}, nil, nil} ->
        {:error,
         ["the task's data (#{path}) is not staged: give submit the data directory (data: <dir>)"]}

      {_data, _dir, _workspace} ->
        :ok
    end
  end

  # A Mix checkout with no declared setup fetches its dependencies once, so `deps/` exists
  # for the agent to read (the bench lane's foreign-task calibration: a run searched
  # `deps/ash/lib` for the framework's DSL, found nothing, and wrote resources that do not
  # compile). Found by resolving the app the way the `run` catalog does
  # (`Harness.Action.Run.app_dir/1`). A checkout that is no Mix project is left alone.
  @default_deps_s 600

  # Stage and check the task's data, then run its setup, in the run's checkout. A repository
  # with an environment contract (`Harness.Drive.Contract`) is provisioned first: its `prepare`
  # and `ready` run in the fresh checkout and a failure refuses the submit with the failing
  # command named (issue #171) — the agent never bootstraps.
  defp prepare(task, workspace, opts) do
    env = env_names(task)

    with :ok <- contract_gate(workspace, opts),
         :ok <-
           prepare_data(
             Map.get(task, :data),
             Map.get(task, :scope, []),
             workspace.path,
             opts[:data]
           ) do
      run_setup(Map.get(task, :setup), workspace.path, env)
    end
  end

  defp env_names(task), do: Map.get(task, :env, []) |> List.wrap() |> Enum.filter(&is_binary/1)

  # The task's declared env names (`env:`) are its own checks' variables. The
  # harness's own variables are never passed to a child and cannot be declared; a
  # refused name is named, never its value.
  defp check_closed_view(task, opts) do
    requested =
      Map.fetch(opts[:variables] || %{}, Harness.Execution.ClosedChildView.setting())

    variables = Harness.Execution.ClosedChildView.record(opts[:variables] || %{})

    cond do
      Harness.Execution.ClosedChildView.required?() and
          match?({:ok, value} when value != "closed", requested) ->
        {:error,
         [
           "the closed child view is required on this host; a run asking for anything other than closed is refused"
         ]}

      Harness.Execution.ClosedChildView.view_for_variables(variables) == "closed" ->
        cond do
          not Harness.Execution.ClosedChildView.available?() ->
            {:error,
             [
               "closed child view is not available on this host: " <>
                 Harness.Execution.ClosedChildView.refusal_reason()
             ]}

          true ->
            case Harness.Execution.ClosedChildView.db_env_names(task.env) do
              [] ->
                case Harness.Execution.ClosedChildView.package_toolchain_problems() do
                  [] ->
                    :ok

                  problems ->
                    {:error,
                     [
                       "closed child view cannot run Mix offline: " <>
                         Enum.join(problems, "; ")
                     ]}
                end

              names ->
                {:error,
                 [
                   "closed child view provides no database; this task declares database settings " <>
                     "(#{Enum.join(names, ", ")}) and is refused under the closed view"
                 ]}
            end
        end

      true ->
        :ok
    end
  end

  defp check_env(task) do
    refused = task |> env_names() |> Enum.filter(&Harness.Execution.ChildEnv.harness_name?/1)

    case refused do
      [] ->
        :ok

      names ->
        {:error,
         [
           "task env names the harness's own variable(s) #{Enum.join(names, ", ")}: " <>
             "HARNESS_* never reaches a child and cannot be declared"
         ]}
    end
  end

  # The repository's contract, when it has one, runs in the fresh checkout. The default tier
  # warms the checkout with the repository's `_build` and `deps` (a fresh worktree shares the
  # git objects but not the build), so the contract's commands and the run itself start warm.
  defp contract_gate(workspace, opts) do
    repo = Keyword.get(opts, :repo)

    if repo do
      dir = workspace.path
      warm(workspace, repo)

      case Contract.load(repo) do
        :none -> :ok
        {:ok, contract} -> Contract.provision(contract, dir)
        {:error, reasons} -> {:error, Enum.join(reasons, "; ")}
      end
    else
      :ok
    end
  end

  # Copy the repository's `_build` and `deps` into the fresh worktree when they exist, so a
  # contract's prepare (or the default deps setup) does not rebuild from nothing. A failure to
  # copy is not fatal: the run falls back to a cold build. The copied dirs are hidden from git
  # through the worktree's own `.git/info/exclude` (worktree-local, never a commit), so the
  # warm copy does not count as the run's changes.
  @warm_dirs ~w(_build deps)

  @doc false
  def warm(%{path: dir, id: id} = workspace, repo) when is_binary(id) do
    copied =
      for name <- @warm_dirs,
          source = Path.join(repo, name),
          target = Path.join(dir, name),
          File.dir?(source) and not File.exists?(target),
          {:ok, _} <- [File.cp_r(source, target)] do
        {"/" <> name <> "/", target}
      end

    case copied do
      [] ->
        :ok

      entries ->
        lines = entries |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
        entry = Enum.map_join(lines, "", &(&1 <> "\n"))

        # The record lives on the workspace row: an ordinary drive never reads
        # a file outside the worktree for allowed exclude lines. If recording
        # fails, drop the copied dirs and run cold rather than hide them.
        case record_warm_exclude(workspace, lines) do
          :ok ->
            write_exclude(dir, entry)

          :error ->
            Enum.each(entries, fn {_line, target} -> File.rm_rf(target) end)
            :ok
        end
    end
  end

  def warm(_workspace, _repo), do: :ok

  defp record_warm_exclude(workspace, lines) do
    case Ash.update(workspace, %{warm_exclude: lines},
           action: :record_warm_exclude,
           actor: Identity.owner_actor()
         ) do
      {:ok, _} -> :ok
      {:error, _} -> :error
    end
  end

  defp write_exclude(dir, entry) do
    # A worktree's `.git` is a file pointing at its gitdir, so the exclude lives in that
    # gitdir, not under the checkout; `--git-path` resolves it either way.
    case Checkout.git(dir, ["rev-parse", "--git-path", "info/exclude"]) do
      {:ok, rel} ->
        path =
          case String.trim(rel) do
            "/" <> _ = absolute -> absolute
            relative -> Path.join(dir, relative)
          end

        File.mkdir_p!(Path.dirname(path))

        existing = File.read(path)

        case File.write(
               path,
               entry <>
                 case(existing,
                   do: (
                     {:ok, text} -> text
                     _ -> ""
                   )
                 ),
               [:write]
             ) do
          _ -> :ok
        end

      {:error, _} ->
        # The exclude could not be written: the run still works cold. The dirs stay
        # visible to git, so a later clean check would name them instead of hiding them.
        :ok
    end
  end

  defp prepare_data(nil, _scope, _dir, _source), do: :ok

  defp prepare_data(%{path: path, digest: digest}, scope, dir, source) do
    staged =
      if source,
        do: Data.stage(Path.expand(source), dir, path),
        else: Data.digest(Path.join(dir, path))

    with {:ok, ^digest} <- staged,
         :ok <- data_ignored(dir, path),
         :ok <- data_outside_scope(dir, path, scope) do
      :ok
    else
      {:ok, other} -> {:error, "the staged data's digest is #{other}, not the task's #{digest}"}
      {:error, reason} -> {:error, reason}
    end
  end

  # Staged data git does not ignore would count as the run's changes.
  defp data_ignored(dir, path) do
    case Checkout.status(dir, path) do
      {:ok, ""} ->
        :ok

      {:ok, _listed} ->
        {:error,
         "the data path #{path} is not ignored by git in the repository: its files would count as the run's changes (add it to .gitignore)"}

      {:error, reason} ->
        {:error, "cannot read the checkout's status: #{reason}"}
    end
  end

  defp data_outside_scope(dir, path, scope) do
    {:ok, files} = Data.files(Path.join(dir, path))

    case Diff.outside_scope(for(f <- files, do: %{"path" => path <> "/" <> f}), scope) do
      all when length(all) == length(files) ->
        :ok

      _some_inside ->
        {:error, "the data path #{path} is read-only: a scope glob covers some of its files"}
    end
  end

  defp run_setup(nil, dir, env), do: default_setup(dir, env)

  defp run_setup(%{command: command, timeout: timeout}, dir, env) do
    case Setup.run(dir, command, timeout, env: env) do
      :ok -> ensure_clean(dir, "setup")
      {:error, reason} -> {:error, reason}
    end
  end

  # No filesystem checkout (a workspace of its own without a path): nothing to fetch into.
  defp default_setup(nil, _env), do: :ok

  defp default_setup(dir, env) do
    case Harness.Action.Run.app_dir(dir) do
      {:ok, rel} ->
        dir = if rel == ".", do: dir, else: Path.join(dir, rel)

        case Setup.run(dir, "mix deps.get", @default_deps_s, env: env) do
          :ok -> ensure_clean(dir, "the default deps setup")
          {:error, reason} -> {:error, "the default deps setup failed: " <> reason}
        end

      {:error, _no_mix_project} ->
        :ok
    end
  end

  defp ensure_clean(dir, what) do
    case Checkout.status(dir, nil) do
      {:ok, ""} ->
        :ok

      {:ok, listed} ->
        {:error,
         "#{what} changed files git does not ignore, which would count as the run's changes: " <>
           (listed |> String.split("\n", trim: true) |> Enum.join(", "))}

      {:error, reason} ->
        {:error, "cannot read the checkout's status after #{what}: #{reason}"}
    end
  end

  defp workspace(opts, key, actor) do
    case {Keyword.get(opts, :repo), Keyword.get(opts, :workspace)} do
      {nil, nil} -> {:error, ["no repository or workspace: submit needs one (repo: <path>)"]}
      {repo, nil} -> checkout(repo, key, opts, actor)
      {nil, id} -> existing(id, actor)
      {_, _} -> {:error, ["give a repository or a workspace, not both"]}
    end
  end

  defp existing(id, actor) do
    case Ash.get(Workspace, id, actor: actor) do
      {:ok, %{status: :ready} = workspace} -> {:ok, workspace, nil}
      {:ok, %{status: status}} -> {:error, ["workspace is #{status}, not ready"]}
      {:error, _} -> {:error, ["no workspace #{inspect(id)}"]}
    end
  end

  defp checkout(repo, key, opts, actor) do
    with {:ok, checkout} <- Checkout.create(repo, key, base: Keyword.get(opts, :base, "HEAD")),
         {:ok, workspace} <- provision(checkout, actor) do
      {:ok, workspace, checkout}
    else
      {:error, reason} -> {:error, [format(reason)]}
    end
  end

  defp provision(checkout, actor) do
    with {:ok, workspace} <-
           Ash.create(
             Workspace,
             Map.take(checkout, [:path, :base, :branch]),
             action: :provision,
             actor: actor
           ),
         {:ok, workspace} <- Ash.update(workspace, %{}, action: :mark_ready, actor: actor) do
      {:ok, workspace}
    else
      {:error, error} ->
        Checkout.release(checkout.path, checkout.branch, checkout.base)
        {:error, format(error)}
    end
  end

  defp discard(workspace, checkout) do
    Checkout.release(checkout.path, checkout.branch, checkout.base)
    Ash.update(workspace, %{}, action: :tear_down, actor: Identity.owner_actor())
  end

  defp start(mission, task, workspace, key, actor, variables) do
    Ash.create(
      Run,
      %{
        agent: mission.agent_key,
        run_key: "drive-" <> key,
        input: task.goal,
        variables:
          variables
          |> Harness.Loop.CallsLeft.record()
          |> Harness.Execution.ClosedChildView.record(),
        subject_type: "Harness.Mission.Workspace",
        subject_id: workspace.id,
        mission_id: mission.id
      },
      action: :start,
      actor: actor
    )
  end

  # --- status -----------------------------------------------------------------------------

  @doc "Where `run_id` is. `{:error, :not_found}` for an id that is no run."
  @spec status(String.t()) :: {:ok, map()} | {:error, :not_found | {:unavailable, String.t()}}
  def status(run_id) do
    with {:ok, run} <- fetch(run_id) do
      reading =
        case RunReadings.read([run.id]) do
          {:ok, readings} -> readings[run.id]
          _ -> nil
        end

      {:ok,
       %{
         run_id: run.id,
         agent_key: run.agent_key,
         agent_role: Roles.role(run.agent_key),
         parent_run_id: run.parent_run_id,
         root_run_id: run.root_run_id,
         delegated_by_id: run.delegated_by_id,
         status: run.status,
         blocked_on: blocked_on(run, reading),
         reading: reading && reading.reading,
         step: run.step_count,
         tool_calls: run.tool_call_count,
         repairs: run.repair_count,
         deadline_at: run.deadline_at,
         error_code: run.error_code,
         blocked_reason: run.blocked_reason,
         park_kind: run.park_kind,
         park_evidence: run.park_evidence,
         needed: Harness.ParkRequest.needed_for(run),
         parks: run.park_count,
         child_isolation:
           Map.put(
             Harness.Execution.ChildEnv.isolation(),
             :view,
             Harness.Execution.ClosedChildView.view(run)
           ),
         child_view: Harness.Execution.ClosedChildView.view(run),
         starting_check: StartingCheck.view(run),
         model: Registry.active()
       }
       |> put_closure(run)}
    end
  end

  @doc """
  Open structured capability and scope requests across runs, grouped by `(what, name)`
  with the run ids and their count. Read-only: this is a list for a person deciding what
  to build or grant, never a grant.
  """
  @spec open_requests() :: {:ok, %{requests: [map()]}} | {:error, term()}
  def open_requests do
    with {:ok, requests} <- Harness.ParkRequest.open_requests() do
      {:ok, %{requests: requests}}
    end
  end

  @doc """
  Read-only run discovery (#215): the rows a surface consumer needs to
  show "all runs", "running runs" or history, without knowing a run id.

  Options: `:status` (one atom or a list — `:queued`, `:running`,
  `:waiting`, `:completed`, `:failed`), `:limit` (default 50, max 500),
  `:before` (an ISO8601 datetime or `%DateTime{}` — rows older than this,
  for cursor pagination; pass the `next_before` of the previous page).

  Returns `{:ok, %{runs: [row], next_before: datetime | nil}}` where each
  row carries the same fields as `status/1` minus the live reading:
  `run_id, mission_id, status, blocked_on, step, tool_calls, repairs,
  parks, error_code, park_kind, park_evidence, agent_key, agent_role,
  parent_run_id, root_run_id, delegated_by_id, child_isolation, created_at`.
  `agent_role` is the role of `agent_key` (`:planner`, `:coder`, `:reviewer`,
  `:verifier`, or `nil` for an agent that plays none); `parent_run_id`,
  `root_run_id` and `delegated_by_id` link a run a role agent delegated to
  its parent (the swimlanes read `agent_role` and group by `root_run_id`).
  """
  def list_runs(opts \\ []) do
    status = opts[:status]
    limit = min(opts[:limit] || 50, 500)

    query =
      Run
      |> Ash.Query.sort(created_on: :desc)
      |> Ash.Query.limit(limit)

    query =
      cond do
        is_nil(status) -> query
        is_list(status) -> Ash.Query.filter(query, status in ^status)
        true -> Ash.Query.filter(query, status == ^status)
      end

    query =
      case opts[:before] do
        %DateTime{} = dt ->
          Ash.Query.filter(query, created_on < ^dt)

        bin when is_binary(bin) ->
          dt = DateTime.from_iso8601(bin)
          Ash.Query.filter(query, created_on < ^dt)

        _ ->
          query
      end

    rows = Ash.read!(query, actor: Identity.owner_actor())

    runs =
      for r <- rows do
        %{
          run_id: r.id,
          mission_id: r.mission_id,
          agent_key: r.agent_key,
          agent_role: Roles.role(r.agent_key),
          parent_run_id: r.parent_run_id,
          root_run_id: r.root_run_id,
          delegated_by_id: r.delegated_by_id,
          status: r.status,
          blocked_on: blocked_on(r, nil),
          step: r.step_count,
          tool_calls: r.tool_call_count,
          repairs: r.repair_count,
          parks: r.park_count,
          error_code: r.error_code,
          park_kind: r.park_kind,
          park_evidence: r.park_evidence,
          needed: Harness.ParkRequest.needed_for(r),
          child_isolation:
            Map.put(
              Harness.Execution.ChildEnv.isolation(),
              :view,
              Harness.Execution.ClosedChildView.view(r)
            ),
          starting_check: StartingCheck.view(r),
          created_at: r.created_on
        }
      end

    next_before =
      case rows do
        [] -> nil
        list -> List.last(list).created_on
      end

    {:ok, %{runs: runs, next_before: next_before}}
  end

  @doc false
  @spec blocked_on(map(), map() | nil) :: String.t()
  def blocked_on(%{status: :waiting, blocked_on: :review}, _reading), do: "review"

  def blocked_on(%{status: :waiting, blocked_on: on}, _reading) when on in [:budget, :limit],
    do: "limit"

  def blocked_on(%{status: :waiting, blocked_on: :human}, _reading), do: "approval"
  def blocked_on(%{status: :waiting, blocked_on: :needs_person}, _reading), do: "stuck"

  def blocked_on(%{status: :waiting}, %{reasons: reasons}) do
    if Enum.any?(reasons, &(&1[:code] == :needs_approval)), do: "approval", else: "none"
  end

  def blocked_on(%{status: :failed, error_code: code}, _reading) when is_binary(code) do
    cond do
      code in ["dead_end", "park_limit", "park_in_child"] ->
        "stuck"

      code =~ ~r/deadline/ ->
        "deadline"

      code =~ ~r/^(timeout|provider|connect|ttfb|rate_limit|overloaded|unavailable)/ ->
        "model_unavailable"

      true ->
        "none"
    end
  end

  def blocked_on(_run, _reading), do: "none"

  # --- events -----------------------------------------------------------------------------

  @doc """
  The run's tool calls with `seq` after `since` (default 0), oldest first, and a `cursor` to pass
  back. Delivery over `Harness.Events` is at most once; these are the journal's rows, so a
  caller that polls misses nothing.
  """
  @spec events(String.t(), non_neg_integer()) :: {:ok, map()} | {:error, :not_found}
  def events(run_id, since \\ 0) when is_integer(since) and since >= 0 do
    with {:ok, run} <- fetch(run_id) do
      rows =
        Harness.ToolCall
        |> Ash.Query.filter(run_id == ^run.id and seq > ^since)
        |> Ash.Query.sort(seq: :asc)
        |> Ash.Query.limit(500)
        |> Ash.read!(actor: Identity.owner_actor())

      events =
        for r <- rows,
            do: %{
              seq: r.seq,
              tool: r.tool,
              status: r.status,
              exit_code: r.exit_code,
              at: r.recorded_at
            }

      {:ok,
       %{
         run_id: run.id,
         events: events,
         cursor: events |> List.last() |> then(&((&1 && &1.seq) || since)),
         status: run.status
       }}
    end
  end

  # --- diff, verdict ----------------------------------------------------------------------

  @doc "What the run changed in its workspace, with the digest `decide(:accept)` binds."
  @spec diff(String.t()) :: {:ok, map()} | {:error, term()}
  def diff(run_id) do
    with {:ok, run} <- fetch(run_id),
         {:ok, workspace} <- run_workspace(run),
         {:ok, diff} <-
           Diff.read(workspace.path, workspace.base, warm_exclude: workspace.warm_exclude || []) do
      scope = scope(run)

      {:ok,
       Map.merge(diff, %{
         run_id: run.id,
         outside_scope: Diff.outside_scope(diff.files, scope)
       })}
    end
  end

  @doc "The done-condition's verdict, the run's final answer, how it ended, and what it cost against its envelope."
  @spec verdict(String.t()) :: {:ok, map()} | {:error, :not_found}
  def verdict(run_id) do
    with {:ok, run} <- fetch(run_id) do
      mission = mission(run)
      verdict = run.verdict || %{}
      formatting = Formatting.view(run)

      {:ok,
       %{
         run_id: run.id,
         verdict: verdict["verdict"],
         reasons: verdict["reasons"] || [],
         criteria:
           for c <- verdict["criteria"] || [] do
             %{
               id: c["id"],
               verdict: c["verdict"],
               stage: c["stage"],
               reasons: c["reasons"] || [],
               detail: c["detail"] || []
             }
           end,
         decision: verdict["decision"],
         answer: answer(run),
         formatting: formatting,
         starting_check: StartingCheck.view(run),
         ended: %{status: run.status, error_code: run.error_code, repairs: run.repair_count},
         cost: %{
           tool_calls: run.tool_call_count,
           tool_calls_limit: mission && mission.max_tool_calls,
           tokens: run.budget_spent,
           tokens_limit: mission && mission.max_prompt_tokens
         }
       }}
    end
  end

  # What the run said when it finished: the reply a read-only task asks for, the summary of any other.
  defp answer(%{output: %{"value" => value}}), do: value
  defp answer(_run), do: nil

  # --- decide, cancel ---------------------------------------------------------------------

  @doc """
  A person's decision on a run waiting for review.

    * `:accept`, with `digest:` the digest `diff/1` returned: refused when the worktree has moved
      since, so a diff nobody read is never approved. A run waiting for review is completed with the
      answer it holds; a run that already completed (its checks found it met) is accepted as it is.
      In a task's own checkout the accepted diff is committed to the task's branch; until then it is
      uncommitted work in the worktree.
    * `:reject`, with `reason:`: fails the run as rejected.
    * `:repair`, with `note:`: queues the run again with the note as a repair turn.

  `{:ok, status}` after the decision, or `{:error, reason}`.
  """
  @spec decide(String.t(), :accept | :reject | :repair, keyword()) ::
          {:ok, map()} | {:error, term()}
  def decide(run_id, decision, opts \\ [])

  def decide(run_id, :accept, opts) do
    with {:ok, _actor} <- accept_actor(opts),
         {:ok, run} <- fetch(run_id),
         {:ok, workspace} <- run_workspace(run),
         {:ok, accepted} <- bound_to_diff(run, opts[:digest]),
         :ok <- acceptance_gate(run, accepted),
         :ok <- no_submodule_changes(workspace),
         # The signature verifies first and the row is written only after the
         # vendor's accept succeeded: a refused accept leaves no acceptance row
         # behind, so no older signature can later carry a change nobody
         # accepted, and the run can be signed again (review of #248, 2 and 3).
         {:ok, fingerprint} <-
           AcceptanceSignature.verify_acceptance(run, {:ok, workspace}, opts[:digest], opts),
         {:ok, decided} <- accept(run, opts[:note], opts),
         {:ok, decided} <-
           record_signed(run, workspace, opts[:digest], fingerprint, opts, decided) do
      result = commit_accepted(run, decided, accepted.tree)
      Formatting.record_run(run.id)
      result
    end
  end

  def decide(run_id, :reject, opts) do
    with {:ok, run} <- fetch(run_id),
         :ok <- require_text(opts[:reason], :reason_required) do
      result = apply_decision(run, :reject, opts[:reason])
      Formatting.record_run(run.id)
      result
    end
  end

  def decide(run_id, :repair, opts) do
    with {:ok, run} <- fetch(run_id),
         :ok <- require_text(opts[:note], :note_required) do
      apply_decision(run, :repair, opts[:note])
    end
  end

  # The run's accept has succeeded: if the signed row then cannot be recorded
  # the run is accepted with no row, and the error says so plainly (review of
  # #248, point G): it cannot land to the default branch until signed again —
  # and decide(:accept) refuses a second accept, so a person must be told.
  defp record_signed(run, workspace, digest, fingerprint, opts, decided) do
    case AcceptanceSignature.record(run, workspace, digest, fingerprint, opts) do
      :ok ->
        {:ok, decided}

      {:error, reason} ->
        {:error,
         {:acceptance_not_recorded,
          "the run is accepted but its signed acceptance could not be recorded " <>
            "(#{inspect(reason)}) — it has no signed row and cannot land to the " <>
            "default branch"}}
    end
  end

  # A run waiting for review is completed by the acceptance; a run the done-condition
  # found met is already completed. Both end with the acceptance recorded through the
  # vendor's `accept` action: once, bound to the digest the caller read, by an actor
  # of the person type (`AshAgent.Mission.Person` refuses anything else). The record
  # is what landing requires, so decide(:accept) leaves nothing for a later
  # step to forget.
  defp accept(%{status: :completed} = run, _note, opts), do: record_acceptance(run, opts)

  defp accept(%{status: :waiting} = run, note, opts) do
    with {:ok, _} <- apply_decision(run, :accept, note),
         # The acceptance filter reads the record's own status: re-fetch the row the
         # decision just completed, or the vendor refuses "this one is waiting".
         {:ok, completed} <- fetch(run.id) do
      record_acceptance(completed, opts)
    end
  end

  # Any other status: the vendor's decide action refuses it with its own teaching error.
  defp accept(run, note, _opts), do: apply_decision(run, :accept, note)

  defp record_acceptance(run, opts) do
    # decide(:accept) has validated the actor (accept_actor/1); nothing defaults here.
    actor = Keyword.fetch!(opts, :actor)

    case Ash.update(run, %{digest: opts[:digest]},
           action: :accept,
           actor: actor
         ) do
      {:ok, _run} ->
        {:ok, %{run_id: run.id, status: run.status, decision: :accept, accepted: true}}

      {:error, error} ->
        {:error, {:acceptance_not_recorded, format(error)}}
    end
  end

  # A task's own checkout keeps what was accepted as a commit on its branch.
  defp commit_accepted(run, decided, candidate_tree) do
    with {:ok, workspace} <- run_workspace(run),
         true <- task_branch?(workspace) do
      message = "Task " <> run.run_key <> ": " <> accepted_title(run)

      with {:ok, base} <- commit_base(workspace),
           {:ok, sha} <- commit_all(workspace, message, base),
           :ok <- same_tree(workspace.path, sha, candidate_tree),
           {:ok, commit_sha} <- record_accepted_commit(run, workspace.path, sha, candidate_tree) do
        {:ok, Map.merge(decided, %{branch: workspace.branch, commit: commit_sha})}
      end
    else
      _not_a_task_checkout -> {:ok, decided}
    end
  end

  # The base tree for the cache rule: the commit the task branch forked from
  # (merge-base of HEAD and the workspace's base), NOT HEAD — the agent's own
  # commits live in HEAD (landing review, point 11 again).
  defp commit_base(workspace) do
    with {:ok, base_sha} <-
           Checkout.git(workspace.path, ["rev-parse", workspace.base <> "^{commit}"]),
         {:ok, mb} <-
           Checkout.git(workspace.path, ["merge-base", "HEAD", String.trim(base_sha)]) do
      {:ok, String.trim(mb)}
    else
      {:error, reason} -> {:error, "cannot read the base commit: " <> inspect(reason)}
    end
  end

  defp commit_all(workspace, message, base) do
    case Checkout.commit_all(workspace.path, message, base) do
      {:ok, sha} -> {:ok, sha}
      {:error, reason} -> {:error, {:accepted_not_committed, reason}}
    end
  end

  # Stores the accepted commit and its tree id on the run's record (signed or
  # unsigned): landing refuses unless the worktree's HEAD is exactly this
  # commit (review of #250, the landing-time tree guard).
  defp record_accepted_commit(run, path, sha, candidate_tree) do
    with {:ok, commit_sha} <- head_or(sha, path),
         {:ok, stored} <-
           Ash.update(
             Ash.get!(Harness.Execution.Run, run.id, actor: Identity.owner_actor()),
             %{accepted_commit: commit_sha, accepted_tree: candidate_tree},
             action: :record_accepted_commit,
             actor: Identity.owner_actor()
           ) do
      {:ok, stored.accepted_commit}
    else
      {:error, %{__exception__: true} = error} ->
        {:error, {:accepted_not_committed, format(error)}}

      {:error, reason} ->
        {:error, {:accepted_not_committed, reason}}
    end
  end

  defp head_or(nil, path) do
    case Checkout.git(path, ["rev-parse", "HEAD"]) do
      {:ok, out} -> {:ok, String.trim(out)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp head_or(sha, _path), do: {:ok, sha}

  # The general guard (review of #250, part 2): the tree of the commit the
  # acceptance made must equal the candidate tree the accepted digest was taken
  # from. Any disagreement — whatever rule produced it — refuses instead of
  # landing something the reviewer never saw.
  defp same_tree(path, sha, candidate_tree) do
    case Checkout.git(path, ["rev-parse", (sha || "HEAD") <> "^{tree}"]) do
      {:ok, out} ->
        committed = String.trim(out)

        if committed == candidate_tree do
          :ok
        else
          {:error,
           {:decided_tree_mismatch,
            "the accept commit's tree (#{committed}) is not the accepted candidate " <>
              "tree (#{candidate_tree}) — the committed change is not what the acceptance " <>
              "digested; refusing"}}
        end

      {:error, reason} ->
        {:error, {:accepted_not_committed, "cannot read the commit's tree: " <> reason}}
    end
  end

  defp accepted_title(run) do
    case mission(run) do
      %{goal_item: "adhoc/" <> key} -> key
      _ -> "accepted"
    end
  end

  defp task_branch?(%{branch: branch}) when is_binary(branch),
    do: String.starts_with?(branch, Checkout.branch_prefix())

  defp task_branch?(_workspace), do: false

  # The actor is required — nothing defaults to the owner, so an agent session
  # cannot accept by omission (landing review, fault C; the owner's rule). An
  # automation actor is refused before anything is written: the vendor's `accept`
  # would refuse it on a completed run anyway, and a waiting run's decision must
  # not be half-written by an actor whose acceptance cannot be recorded (fault B).
  # The owner's rule for throwaway work needs the vendor to admit a named
  # automation principal; until that change, an agent session cannot accept at all.
  defp accept_actor(opts) do
    case opts[:actor] do
      nil ->
        {:error,
         {:actor_required,
          "decide :accept needs an actor: the owner identity accepts main-bound work; " <>
            "automation identities are refused (pass actor: Harness.Execution.Identity.owner_actor() " <>
            "or an automation actor for throwaway work once the vendor admits it)"}}

      %{type: :automation} ->
        {:error,
         {:actor_refused,
          "an automation identity cannot accept: a person records an acceptance, " <>
            "through the owner identity"}}

      actor ->
        {:ok, actor}
    end
  end

  defp require_text(text, error) when is_binary(text) do
    if String.trim(text) == "", do: {:error, error}, else: :ok
  end

  defp require_text(_text, error), do: {:error, error}

  defp no_submodule_changes(%{path: path, base: base}) do
    case Harness.Mission.SubmoduleChanges.changed(path, base) do
      {:ok, []} ->
        :ok

      {:ok, changes} ->
        {:error, {:submodule_changes, Harness.Mission.SubmoduleChanges.message(changes)}}

      {:error, reason} ->
        {:error, {:submodule_changes, "could not check submodule changes: #{inspect(reason)}"}}
    end
  end

  defp bound_to_diff(_run, nil), do: {:error, :digest_required}

  defp bound_to_diff(run, digest) do
    with {:ok, %{digest: current, tree: tree, base_tree: base_tree, files: files}} <-
           diff(run.id) do
      if current == digest,
        do: {:ok, %{tree: tree, base_tree: base_tree, files: files}},
        else: {:error, {:diff_changed, current}}
    end
  end

  @doc false
  def acceptance_gate(run, %{files: files, tree: tree, base_tree: base_tree})
      when is_list(files) do
    with :ok <- refuse_hidden_change_rows(files),
         :ok <- no_files_changed(run, tree, base_tree) do
      :ok
    end
  end

  def acceptance_gate(_run, _diff), do: {:error, {:unreadable_diff, "the diff could not be read"}}

  # A non-read-only change whose candidate tree equals its base tree is never signed or
  # accepted: a documentation/refactoring task's visible check can have passed on the base
  # already. A read-only question is expected to change nothing. The mission is resolved
  # through the root run so a delegated child sees the same rule.
  defp no_files_changed(run, tree, base_tree)
       when is_binary(tree) and is_binary(base_tree) do
    if String.trim(tree) == String.trim(base_tree) do
      read_only? =
        case RunMission.for_run(run) do
          {:ok, mission} -> Catalogue.read_only_mission?(mission)
          _error -> false
        end

      if read_only? do
        :ok
      else
        {:error, {:no_files_changed, no_files_message()}}
      end
    else
      :ok
    end
  end

  defp no_files_changed(_run, _tree, _base_tree), do: :ok

  defp refuse_hidden_change_rows(files) do
    hidden =
      Enum.filter(files, fn
        %{"path" => path} when is_binary(path) -> String.starts_with?(path, ".git/tampered")
        _other -> false
      end)

    case hidden do
      [] ->
        :ok

      rows ->
        paths = Enum.map(rows, & &1["path"])
        {:error, {:tampered, "the diff reports a hidden change: " <> Enum.join(paths, ", ")}}
    end
  end

  defp no_files_message do
    "no files changed: a non-read-only task must change at least one file; " <>
      "a task that rightly needs no edit must be marked read_only: true"
  end

  defp apply_decision(run, decision, note) do
    run
    |> Ash.Changeset.for_update(:decide, %{decision: decision, note: note},
      actor: Identity.owner_actor()
    )
    |> Ash.update()
    |> case do
      {:ok, run} -> {:ok, %{run_id: run.id, status: run.status, decision: decision}}
      {:error, error} -> {:error, {:not_decidable, format(error)}}
    end
  end

  @doc """
  Let a parked run (`blocked_on: "stuck"`, `waiting`) go on, with the `note:` that says what the
  person changed; the note is the run's next user turn. A run that comes back to the same place
  parks again, and one that has been parked `max_parks` times fails as `park_limit`.
  """
  @spec resume(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def resume(run_id, opts \\ []) do
    with {:ok, run} <- fetch(run_id),
         :ok <- resume_approval(run, opts[:note]),
         :ok <- optional_text(opts[:note]) do
      run
      |> Ash.Changeset.for_update(:resume, %{note: opts[:note]}, actor: Identity.owner_actor())
      |> Ash.update()
      |> case do
        {:ok, run} -> {:ok, %{run_id: run.id, status: run.status}}
        {:error, error} -> {:error, {:not_resumable, format(error)}}
      end
    end
  end

  # A typed stop with a missing capability or a scope change asks for a new
  # approval. A person can still resume the same run by saying explicitly why
  # in a note: the model picks the stop kind and can be wrong.
  defp resume_approval(run, note) do
    kind = run.park_kind && to_string(run.park_kind)

    if kind in ["capability_missing", "scope_must_change"] and blank?(note) do
      {:error, {:approval_required, kind}}
    else
      :ok
    end
  end

  defp blank?(nil), do: true
  defp blank?(text) when is_binary(text), do: String.trim(text) == ""
  defp blank?(_), do: false

  @doc """
  Carry on from a run that `completed` or `failed`, with the `note:` as the next turn, in a new
  run that starts from the ended run's conversation, in the same workspace and under the same
  mission. The ended run stays as it was. A run is continued once: continue its latest
  continuation to carry on again.
  `{:ok, %{run_id:, continued_from:, status:}}` where `run_id` is the new run.
  """
  @spec continue(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def continue(run_id, opts) do
    with {:ok, run} <- fetch(run_id),
         :ok <- require_text(opts[:note], :note_required) do
      Run
      |> Ash.Changeset.for_create(
        :continue,
        %{run_id: run.id, run_key: "continue-" <> Ecto.UUID.generate(), note: opts[:note]},
        actor: Identity.owner_actor()
      )
      |> Ash.create()
      |> case do
        {:ok, new} -> {:ok, %{run_id: new.id, continued_from: run.id, status: new.status}}
        {:error, error} -> {:error, {:not_continuable, format(error)}}
      end
    end
  end

  defp optional_text(nil), do: :ok
  defp optional_text(text), do: require_text(text, :note_required)

  @doc """
  Land the accepted change of a completed run into its repository: rebase onto the fresh base,
  rerun the task's check, fast-forward the base branch one change at a time. See
  `Harness.Drive.Integration.land/2` for the outcome shapes; `opts[:task]` is the task text the
  run was submitted with, which carries the scope the landing locks and the gate it reruns.
  """
  @spec land(String.t(), keyword()) :: Harness.Drive.Integration.outcome()
  def land(run_id, opts \\ []), do: Integration.land(run_id, opts)

  @doc """
  Refuse and close a run that has not finished: stores the person's reason,
  actor and time, cancels the run, and marks the outcome `"refused"` so it is
  distinct from a plain `cancel/1`. The checkout is released separately with
  `release/1`.
  """
  @spec close(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def close(run_id, opts \\ []) do
    actor = opts[:actor] || Identity.owner_actor()
    reason = opts[:reason] || opts[:note]

    with {:ok, run} <- fetch(run_id),
         :ok <- require_text(reason, :reason_required),
         {:ok, actor_id, actor_type} <- actor_fields(actor),
         :ok <- not_closed(run.id),
         :ok <- closable(run) do
      case Harness.Repo.transaction(fn ->
             try do
               with {:ok, cancelled} <- cancel_run(run),
                    {:ok, closure} <-
                      record_closure(run, reason, actor, actor_id, actor_type) do
                 %{
                   run_id: run.id,
                   status: cancelled.status,
                   outcome: closure.outcome,
                   reason: closure.reason,
                   actor: closure.actor_id,
                   closed_at: closure.closed_at
                 }
               else
                 {:error, reason} -> Harness.Repo.rollback(reason)
               end
             rescue
               error -> Harness.Repo.rollback({:record_failed, format(error)})
             catch
               kind, value -> Harness.Repo.rollback({:record_failed, {kind, value}})
             end
           end) do
        {:ok, result} -> {:ok, result}
        {:error, reason} when is_atom(reason) -> {:error, reason}
        {:error, reason} when is_tuple(reason) -> {:error, reason}
        {:error, error} -> {:error, {:not_closable, format(error)}}
      end
    else
      {:error, reason} when is_atom(reason) -> {:error, reason}
      {:error, reason} when is_tuple(reason) -> {:error, reason}
      {:error, error} -> {:error, {:not_closable, format(error)}}
    end
  end

  defp actor_fields(actor) do
    id = Map.get(actor, :id) || actor[:id]

    if is_binary(id) and id != "" do
      {:ok, id, to_string(Map.get(actor, :type) || actor[:type] || "person")}
    else
      {:error, :actor_required}
    end
  end

  defp record_closure(run, reason, actor, actor_id, actor_type) do
    attrs = %{
      run_id: run.id,
      reason: reason,
      actor_id: actor_id,
      actor_type: actor_type,
      outcome: "refused"
    }

    Closure
    |> Ash.Changeset.for_create(:record, attrs, actor: actor)
    |> Ash.create()
  end

  defp cancel_run(run) do
    run
    |> Ash.Changeset.for_update(:request_cancel, %{}, actor: Identity.owner_actor())
    |> Ash.update()
    |> case do
      {:ok, run} -> {:ok, run}
      {:error, error} -> {:error, {:not_cancellable, format(error)}}
    end
  end

  defp closable(%{status: status}) when status in [:queued, :running, :waiting], do: :ok
  defp closable(%{status: status}), do: {:error, {:not_closable, status}}

  defp not_closed(run_id) do
    if Closure.for_run(run_id), do: {:error, :already_closed}, else: :ok
  end

  defp put_closure(status, run) do
    closure = Closure.for_run(run.id)

    Map.merge(status, %{
      closed: closure != nil,
      outcome:
        cond do
          closure -> closure.outcome
          run.status == :cancelled -> "cancelled"
          true -> nil
        end,
      closed_reason: closure && closure.reason,
      closed_by: closure && closure.actor_id,
      closed_at: closure && closure.closed_at
    })
  end

  @doc "Cancel a run that has not finished."
  @spec cancel(String.t()) :: {:ok, map()} | {:error, term()}
  def cancel(run_id) do
    with {:ok, run} <- fetch(run_id) do
      run
      |> Ash.Changeset.for_update(:request_cancel, %{}, actor: Identity.owner_actor())
      |> Ash.update()
      |> case do
        {:ok, run} -> {:ok, %{run_id: run.id, status: run.status}}
        {:error, error} -> {:error, {:not_cancellable, format(error)}}
      end
    end
  end

  @doc """
  Remove the checkout of a finished task (completed, failed or cancelled). Its branch is kept when
  it holds an accepted change, deleted otherwise. Only a checkout `submit/2` made from a repository
  is removed; a workspace someone else set up is left alone.
  """
  @spec release(String.t()) :: {:ok, map()} | {:error, term()}
  def release(run_id) do
    with {:ok, run} <- fetch(run_id),
         :ok <- ended(run),
         {:ok, workspace} <- run_workspace(run),
         true <- task_branch?(workspace) || {:error, :not_a_task_checkout},
         {:ok, branch} <- Checkout.release(workspace.path, workspace.branch, workspace.base),
         {:ok, _} <-
           Ash.update(workspace, %{}, action: :tear_down, actor: Identity.owner_actor()) do
      {:ok, %{run_id: run.id, branch: workspace.branch, branch_kept: branch == :kept}}
    else
      {:error, reason} when is_binary(reason) -> {:error, {:release_failed, reason}}
      other -> other
    end
  end

  defp ended(%{status: status}) when status in [:completed, :failed, :cancelled], do: :ok
  defp ended(%{status: status}), do: {:error, {:not_ended, status}}

  # --- reads ------------------------------------------------------------------------------

  # Only a missing run is `:not_found`; a database that cannot be read is `:unavailable`, so a caller
  # does not conclude a run does not exist from a runtime that cannot see its rows.
  @doc "One run by id, for the owner-facing CLI (mix harness.acceptance)."
  def fetch(run_id) do
    case Ash.get(Run, run_id, actor: Identity.owner_actor()) do
      {:ok, run} ->
        {:ok, run}

      {:error, %Ash.Error.Invalid{errors: errors} = error} ->
        if missing?(errors),
          do: {:error, :not_found},
          else: {:error, {:unavailable, format(error)}}

      {:error, error} ->
        {:error, {:unavailable, format(error)}}
    end
  end

  defp missing?(errors) do
    Enum.any?(errors, fn
      %Ash.Error.Query.NotFound{} -> true
      %Ash.Error.Invalid.InvalidPrimaryKey{} -> true
      _ -> false
    end)
  end

  defp run_workspace(%{subject_type: type, subject_id: id})
       when type in ["Harness.Mission.Workspace", "Elixir.Harness.Mission.Workspace"] and
              is_binary(id) do
    case Ash.get(Workspace, id, actor: Identity.owner_actor()) do
      {:ok, workspace} -> {:ok, workspace}
      {:error, _} -> {:error, :no_workspace}
    end
  end

  defp run_workspace(_run), do: {:error, :no_workspace}

  defp mission(%{mission_id: nil}), do: nil

  defp mission(%{mission_id: id}) do
    case Ash.get(Harness.Execution.Mission, id, actor: Identity.owner_actor()) do
      {:ok, mission} -> mission
      _ -> nil
    end
  end

  defp scope(run) do
    case RunMission.for_run(run) do
      {:ok, %{write_scope: %{"paths" => paths}}} when is_list(paths) -> paths
      _ -> []
    end
  end

  @max_exception_chars 240

  # A refusal names its reasons ("not_resumable: not parked, or ..."), not the Ash
  # error's class render ("Invalid Error", "Bread Crumbs", file/line frames).
  # Wrapped causes are walked: a node with no message field of its own (a Splode
  # error around a database exception, a nested error list) names its cause, so
  # a real failure is never hidden behind a bare "refused". Only exception-derived
  # text is capped and sanitized; the harness's own refusals (a failed setup tail,
  # say) pass through unchanged. A database exception keeps only its PostgreSQL
  # code, code name and constraint name, never its message, SQL, row values,
  # file/line metadata or an unknown term's inspect.
  defp format(%{errors: errors} = error) when is_list(errors) do
    errors
    |> Enum.flat_map(&reasons/1)
    |> Enum.uniq()
    |> case do
      [] -> if Map.get(error, :__exception__), do: exception_reason(error), else: "refused"
      reasons -> Enum.join(reasons, "; ")
    end
  end

  defp format(%{__exception__: true} = error), do: exception_reason(error)
  defp format(other) when is_binary(other), do: other
  defp format(other) when is_atom(other), do: inspect(other)
  defp format(_other), do: "refused"

  # The reasons one error node names: its own message when it has one, else
  # what it wraps (`errors:` on a class, `error:` on a Splode error, or the
  # exception's own message).
  defp reasons(%Postgrex.Error{} = error), do: [exception_reason(error)]

  defp reasons(%{errors: errors} = node) when is_list(errors) do
    case own_reason(node) do
      nil -> Enum.flat_map(errors, &reasons/1)
      reason -> [reason]
    end
  end

  defp reasons(node) do
    case own_reason(node) do
      nil -> cause_reasons(node)
      reason -> [reason]
    end
  end

  defp own_reason(%{message: m}) when is_binary(m) and m != "", do: m
  defp own_reason(%{field: f, message: m}) when is_binary(m) and m == "", do: to_string(f)
  defp own_reason(_), do: nil

  defp cause_reasons(%{error: %{errors: errors}}) when is_list(errors),
    do: Enum.flat_map(errors, &reasons/1)

  defp cause_reasons(%{error: %{__exception__: true} = error}), do: [exception_reason(error)]

  defp cause_reasons(%{error: message}) when is_binary(message) and message != "",
    do: [safe_binary_reason(message)]

  defp cause_reasons(%{__exception__: true} = error), do: [exception_reason(error)]
  defp cause_reasons(_), do: []

  # Ash can render an exception to a "** (...) ..." string before it reaches us.
  # Find that marker wherever it starts, and turn only known database shapes into
  # a small fixed reason; every other rendered exception is "unknown exception".
  defp safe_binary_reason(message) when is_binary(message) do
    case :binary.match(message, "** (") do
      {pos, _} ->
        text = binary_part(message, pos, byte_size(message) - pos)
        rendered_exception_reason(text)

      :nomatch ->
        message
    end
  end

  defp rendered_exception_reason(text) do
    cond do
      String.starts_with?(text, "** (DBConnection.ConnectionError)") -> "database unreachable"
      String.starts_with?(text, "** (Postgrex.Error)") -> postgres_text_reason(text)
      String.starts_with?(text, "** (Ecto.ConstraintError)") -> ecto_constraint_text_reason(text)
      true -> "unknown exception"
    end
  end

  defp postgres_text_reason(text) do
    line = text |> String.split("\n", parts: 2) |> hd()

    case Regex.run(
           ~r/^\*\* \(Postgrex\.Error\)\s+[A-Z]+\s+([0-9A-Z]{5})\s+\(([a-z0-9_]+)\)/,
           line
         ) do
      [_, code, name] ->
        cap(database_error_reason(code, name, constraint_from_text(text)))

      _ ->
        "database error"
    end
  end

  defp ecto_constraint_text_reason(text) do
    case Regex.run(~r/^\s*\*\s+:?["'`]?([A-Za-z0-9_.$-]+)["'`]?\s+\(([a-z_]+)\)/m, text) do
      [_, constraint, type] -> cap(database_constraint_reason(constraint, type))
      _ -> "database constraint error"
    end
  end

  defp constraint_from_text(text) do
    case Regex.run(~r/^\s*constraint:\s*([^\r\n]+)$/m, text) do
      [_, value] ->
        value = value |> String.trim() |> String.trim("\"")

        if Regex.match?(~r/^[A-Za-z0-9_.$-]+$/, value), do: value, else: nil

      _ ->
        nil
    end
  end

  defp exception_reason(%Postgrex.Error{postgres: nil}), do: "database unreachable"
  defp exception_reason(%DBConnection.ConnectionError{}), do: "database unreachable"

  defp exception_reason(%Postgrex.Error{postgres: postgres}) when is_map(postgres) do
    cap(
      database_error_reason(
        pg_text(postgres, :pg_code),
        pg_text(postgres, :code),
        pg_text(postgres, :constraint)
      )
    )
  end

  defp exception_reason(%Postgrex.Error{}), do: "database error"

  defp exception_reason(%Ecto.ConstraintError{type: type, constraint: constraint}) do
    constraint = safe_name(constraint)
    type = safe_name(type)

    cond do
      constraint && type -> cap(database_constraint_reason(constraint, "#{type}_constraint"))
      constraint -> cap(database_constraint_reason(constraint, "constraint"))
      true -> "database constraint error"
    end
  end

  defp exception_reason(%Ash.Error.Unknown.UnknownError{error: message})
       when is_binary(message) and message != "" do
    rendered_or_capped(message)
  end

  defp exception_reason(%Ash.Error.Unknown.UnknownError{}), do: "refused"

  defp exception_reason(%Ash.Error.Query.NotFound{}), do: "not found"

  defp exception_reason(%AshStateMachine.Errors.NoMatchingTransition{
         old_state: old_state,
         target: target
       }) do
    cond do
      old_state && target -> "cannot go from #{state_name(old_state)} to #{state_name(target)}"
      old_state -> "cannot go from #{state_name(old_state)}"
      target -> "cannot go to #{state_name(target)}"
      true -> "transition not allowed"
    end
  end

  defp exception_reason(%Ash.Error.Changes.Required{field: field}),
    do: required_field_reason(field)

  defp exception_reason(%Ash.Error.Query.Required{field: field}),
    do: required_field_reason(field)

  defp exception_reason(%Ash.Error.Invalid.NoSuchInput{input: input}) do
    case safe_name(input) do
      nil -> "unknown input"
      name -> "unknown input #{name}"
    end
  end

  defp exception_reason(%Ash.Error.Changes.StaleRecord{}), do: "changed since it was read"

  defp exception_reason(%Ash.Error.Forbidden.Policy{}), do: "forbidden"
  defp exception_reason(%Ash.Error.Forbidden.ForbiddenField{}), do: "forbidden"
  defp exception_reason(%Ash.Error.Forbidden{}), do: "forbidden"
  defp exception_reason(%{class: :forbidden}), do: "forbidden"
  defp exception_reason(%{class: :invalid}), do: "invalid"

  # Every other exception struct gets the same fixed shape as its rendered text:
  # no message, term, host or port; the error type's short name is the safe part.
  defp exception_reason(%{__exception__: true} = error) do
    case Map.get(error, :__struct__) do
      module when is_atom(module) and not is_nil(module) ->
        module |> Module.split() |> List.last()

      _ ->
        "unknown exception"
    end
  rescue
    _ -> "unknown exception"
  end

  defp state_name(value) when is_atom(value) or is_binary(value),
    do: value |> to_string() |> safe_name() || "unknown"

  defp state_name(value), do: to_string(value)

  defp rendered_or_capped(message) do
    case :binary.match(message, "** (") do
      {pos, _} ->
        text = binary_part(message, pos, byte_size(message) - pos)
        rendered_exception_reason(text)

      :nomatch ->
        cap(message)
    end
  end

  defp safe_name(value) when is_binary(value) do
    if Regex.match?(~r/^[A-Za-z0-9_.$-]+$/, value), do: value, else: nil
  end

  defp safe_name(value) when is_atom(value) and not is_nil(value),
    do: safe_name(Atom.to_string(value))

  defp safe_name(_), do: nil

  defp required_field_reason(field) do
    case safe_name(field) do
      nil -> "field is required"
      name -> "#{name} is required"
    end
  end

  defp database_constraint_reason(constraint, type) do
    "database constraint error #{constraint} (#{type})"
  end

  defp database_error_reason(pg_code, code_name, constraint) do
    header =
      case {pg_code, code_name} do
        {nil, nil} -> "database error"
        {code, nil} -> "database error #{code}"
        {nil, name} -> "database error (#{name})"
        {code, name} when code == name -> "database error #{code}"
        {code, name} -> "database error #{code} (#{name})"
      end

    if constraint, do: header <> " (constraint #{constraint})", else: header
  end

  defp pg_text(map, key) do
    value = Map.get(map, key) || Map.get(map, Atom.to_string(key))

    cond do
      is_binary(value) and value != "" -> value
      is_atom(value) and not is_nil(value) -> Atom.to_string(value)
      true -> nil
    end
  end

  defp cap(text) when is_binary(text) do
    if String.length(text) <= @max_exception_chars do
      text
    else
      String.slice(text, 0, @max_exception_chars - 3) <> "..."
    end
  end

  @doc false
  # The refusal text a caller sees for an error; exposed for the formatter's test.
  def format_refusal(reason), do: format(reason)
end
