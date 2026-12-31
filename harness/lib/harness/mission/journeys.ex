defmodule Harness.Mission.Journeys do
  @moduledoc """
  The journeys stage of a mission's done-condition (stage 2 of
  `AshAgent.Mission.DoneCondition`): the journeys a goal names and the journeys
  the run's change touches, each decided by `AshJourneys.Criterion`.

  - **Named:** a criterion with `"journey"` is met when the journey's approved
    run proves it now (`AshJourneys.Lock.verify/6`).
  - **Touched:** the journeys the change touches come from
    `mix ash_agent.journeys --touched BEFORE` in the worktree's application,
    where `BEFORE` is the semantic manifest `record_before/1` wrote before the
    run changed anything (`before_path/1`). A touched journey is met only by an
    approved run that tested the change itself: its CI job's tree is the
    change's tree (trees, not commits, so a squash merge still matches). A
    change that is not committed has no tree, so its touched journeys wait on a
    person.

  An application that declares no journeys (`config :ash_journeys, journeys:`)
  has nothing a change could touch: no manifest is written or read, and the
  stage costs nothing. The harness itself declares none today; an application
  that starts in this host and declares journeys gets the stage as it is.

  Unknown never passes: a declared-journeys application whose before-manifest
  is missing, or whose touched query fails, gets one `insufficient` entry naming
  why, and the run waits on a person.
  """

  alias AshJourneys.Criterion

  @before ".ash_agent/manifest.before.json"
  @cap_s 900

  @doc "Where `record_before/1` writes the manifest, in the worktree."
  @spec before_path(String.t()) :: String.t()
  def before_path(worktree), do: Path.join(worktree, @before)

  @doc "Whether the application declares any journey (no manifest work otherwise)."
  @spec declared?() :: boolean()
  def declared? do
    match?({:ok, journeys} when map_size(journeys) > 0, declared())
  end

  @doc """
  Write the worktree application's semantic manifest before the run changes
  anything. `:ok` with nothing to do when no journey is declared.
  """
  @spec record_before(String.t()) :: :ok | {:error, String.t()}
  def record_before(worktree, opts \\ []) do
    if declared?() do
      path = before_path(worktree)
      File.mkdir_p!(Path.dirname(path))

      case run_runner(
             app_dir(worktree),
             "mix ash_agent.manifest --out #{quote_shell(path)}",
             opts,
             worktree
           ) do
        {:ok, 0, _out} -> :ok
        {:ok, code, out} -> {:error, "mix ash_agent.manifest exited #{code}: #{tail(out)}"}
        :error -> {:error, "mix ash_agent.manifest could not run"}
      end
    else
      :ok
    end
  end

  @doc """
  The journeys the change in `worktree` touches, as `mix ash_agent.journeys
  --touched` reports them (`%{"journeys" => [%{"id", "reasons"}]}`): `{:ok, []}`
  when no journey is declared.
  """
  @spec touched(String.t()) :: {:ok, list() | map()} | {:error, String.t()}
  def touched(worktree, opts \\ []) do
    path = before_path(worktree)

    cond do
      not declared?() ->
        {:ok, []}

      not File.exists?(path) ->
        {:error,
         "no semantic manifest was recorded before the change, so the journeys it touches are unknown"}

      true ->
        out_path = Path.join(Path.dirname(path), "journeys.touched.json")
        _ = File.rm(out_path)

        command =
          "mix ash_agent.journeys --touched #{quote_shell(path)} --out #{quote_shell(out_path)}"

        case run_runner(app_dir(worktree), command, opts, worktree) do
          {:ok, 0, _out} ->
            read_report(out_path)

          {:ok, code, out} ->
            {:error, "mix ash_agent.journeys --touched exited #{code}: #{tail(out)}"}

          :error ->
            {:error, "mix ash_agent.journeys --touched could not run"}
        end
    end
  end

  @doc """
  The stage's verdict entries for `criteria` (the goal's journey criteria) over
  the change in `worktree` (or none: a run with no workspace has no change, so
  only the named journeys are decided). Options go to `AshJourneys.Criterion.entries/2`.
  """
  @spec entries([map()], String.t() | nil, keyword()) :: [map()]
  def entries(criteria, worktree, opts \\ []) do
    case worktree && touched(worktree, opts) do
      {:error, reason} ->
        [
          %{
            "id" => "journeys/touched",
            "version" => 1,
            "verdict" => "insufficient",
            "reasons" => [reason]
          }
          | decide(criteria, worktree, [], opts)
        ]

      {:ok, touched} ->
        decide(criteria, worktree, touched, opts)

      nil ->
        decide(criteria, nil, [], opts)
    end
  end

  defp decide(criteria, worktree, touched, opts) do
    Criterion.entries(
      criteria,
      Keyword.merge(
        [
          root: root(worktree),
          declared: declared(),
          touched: touched
        ] ++ change(worktree, touched, opts),
        opts
      )
    )
  end

  # The change's tree and commit: HEAD of a clean worktree. Uncommitted changes
  # have neither (HEAD is then the base, whose approved runs say nothing of
  # them). The tree decides; the commit only names the change in reasons.
  defp change(nil, _touched, _opts), do: []
  defp change(_worktree, [], _opts), do: []

  defp change(worktree, _touched, opts) do
    with {:ok, 0, ""} <- run_runner(worktree, "git status --porcelain=v1 -uall", opts, worktree),
         {:ok, 0, out} <-
           run_runner(worktree, "git rev-parse HEAD 'HEAD^{tree}'", opts, worktree),
         [commit, tree] <- String.split(out, "\n", trim: true) do
      [tree: tree, commit: commit]
    else
      _ -> []
    end
  end

  defp root(nil), do: File.cwd!()
  defp root(worktree), do: app_dir(worktree)

  defp app_dir(worktree), do: Path.join(worktree, "harness")

  defp declared do
    Keyword.get_lazy(config(), :declared, &AshJourneys.Lock.declared/0)
  end

  defp read_report(path) do
    with {:ok, json} <- File.read(path),
         {:ok, %{"journeys" => journeys} = impact} when is_list(journeys) <- Jason.decode(json) do
      {:ok, impact}
    else
      {:ok, other} -> {:error, "unexpected touched report: #{inspect(other, limit: 5)}"}
      {:error, %Jason.DecodeError{}} -> {:error, "the touched report is not JSON"}
      {:error, reason} -> {:error, "no touched report: #{inspect(reason)}"}
    end
  end

  # Swappable in tests (`config :harness, Harness.Mission.Journeys, runner: fun, declared: ...`);
  # real commands otherwise, `System.cmd` only (AGENTS.md).
  defp runner, do: Keyword.get(config(), :runner, &sh/2)

  defp config, do: Application.get_env(:harness, __MODULE__, [])

  defp run_runner(cwd, command, opts, worktree) do
    view = Keyword.get(opts, :closed_view) in [true, "closed", :closed]
    root = Keyword.get(opts, :view_worktree, worktree)

    previous = {Process.get({__MODULE__, :view}), Process.get({__MODULE__, :worktree})}

    Process.put({__MODULE__, :view}, view)
    Process.put({__MODULE__, :worktree}, root)

    try do
      runner().(cwd, command)
    after
      {old_view, old_worktree} = previous

      if is_nil(old_view),
        do: Process.delete({__MODULE__, :view}),
        else: Process.put({__MODULE__, :view}, old_view)

      if is_nil(old_worktree),
        do: Process.delete({__MODULE__, :worktree}),
        else: Process.put({__MODULE__, :worktree}, old_worktree)
    end
  end

  defp sh(cwd, command) do
    view = Process.get({__MODULE__, :view}, false)
    worktree = Process.get({__MODULE__, :worktree})

    full =
      "cd #{quote_shell(cwd)} 2>/dev/null && timeout -k 10 #{@cap_s} sh -c #{quote_shell(command)} 2>&1"

    case System.cmd("/bin/sh", ["-c", full],
           env:
             Harness.Execution.ChildEnv.for_child(
               closed_view: view,
               worktree: if(view, do: worktree)
             )
         ) do
      {_out, 124} -> :error
      {out, code} -> {:ok, code, out}
    end
  rescue
    _ -> :error
  end

  defp tail(out) do
    size = byte_size(out)
    if size > 800, do: binary_part(out, size - 800, 800), else: out
  end

  defp quote_shell(word), do: "'" <> String.replace(word, "'", "'\\''") <> "'"
end
