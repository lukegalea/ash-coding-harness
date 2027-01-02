# SPDX-FileCopyrightText: 2026 Luke Galea
#
# SPDX-License-Identifier: MIT
defmodule Harness.Drive.Integration do
  @moduledoc """
  Land an accepted task checkout into its repository: rebase onto the fresh base, rerun the
  task's check (the repository's gate as the task declares it), then move the landing branch to
  the rebased head — one change at a time, and a failing gate is never merged.

  History note: a file the run committed under a cache name, or added and then
  deleted between commits, is not in the landed tree but remains in the branch
  history; the reviewer sees it only in the commits. Squashing at accept would
  remove it and is not done.

  The landing branch is where the change goes back to: `opts[:base_branch]`, or, when unnamed,
  the one local branch whose tip is the checkout's base commit (refused when none or several
  carry it, so a change never lands to a guess). The move is a `git update-ref` of that branch
  to the rebased head in the common repository: the branch may be checked out in the
  repository's own working tree, where a fetch would refuse, and on a forge this step is a push.
  It is a fast-forward by construction — the head was rebased onto the base a step before.

  The write scope is the lock. Two landings whose scopes overlap run in sequence: `land/2` holds
  an in-process lock on the scope pair while it works, and a landing that overlaps one in flight
  is refused `{:busy, follow:}` with the run it must follow. The lock is this VM's operational
  state; a landing never survives a restart, so nothing holds over one. (A fleet-wide lock is a
  `git update-ref` claim in the repository — the design note's next step, not this one.)

  A rebase that conflicts aborts, starts the design's narrow `continue` run on the same run
  (its note names the conflicted files and the fresh base), and returns `{:conflict, ...}` with
  the new run's id. The ended run stays as it was; the continuation's tests decide whether the
  resolution lands. A gate that fails after the rebase leaves the worktree rebased, returns
  `{:gate, ...}` and lands nothing. A landed checkout is released: its change is in the landing
  branch, so the task's branch is deleted and the workspace torn down, the same end a refused
  submit leaves.

  The run must be `completed` — its checks found it met, or a person accepted it — and live on a
  task checkout (`Harness.Drive.Checkout`, branch `harness/<key>`). A run nobody decided on is
  refused, so a diff nobody read never lands. No agent runs git: landing is this module's job,
  reached as `Harness.Drive.land/2` and as `harness land <run>` on the CLI. The design note is
  `docs/design/2026-12-23-work-repo-governance.md`, "Integration, environment and pins"; the
  issue is #172.
  """

  alias Harness.Drive.{Checkout, Setup}
  alias Harness.Drive.Task
  alias Harness.Execution.Identity
  alias Harness.Mission.{Catalogue, Checks}
  alias Harness.Mission.Workspace

  @typedoc "The outcome of `land/2`."
  @type outcome ::
          {:ok, %{run_id: String.t(), commit: String.t(), branch: String.t()}}
          | {:conflict, %{continue_run_id: String.t() | nil, files: [String.t()]}}
          | {:gate, %{reason: String.t()}}
          | {:busy, %{follow: String.t()}}
          | {:error, String.t()}

  @doc """
  Land the accepted change of `run_id`. `opts[:task]` is the task text the run was submitted
  with: its `scope:` is the write scope the landing locks and its `test:` is the gate rerun
  after the rebase. Without it the scope is empty (so no other landing is excluded) and no gate
  runs; only a caller that holds the task should land without it. `opts[:base_branch]` names the
  landing branch when the base commit's branch is not unambiguous.
  """
  @spec land(String.t(), keyword()) :: outcome()
  def land(run_id, opts \\ []) do
    case Harness.Drive.Landing.for_run(run_id) do
      [receipt | _] ->
        {:error,
         "run #{run_id} has already landed at #{receipt.landed_commit} on #{receipt.branch}"}

      [] ->
        land_unlanded(run_id, opts)
    end
  end

  defp land_unlanded(run_id, opts) do
    with {:ok, run} <- landed_run(run_id),
         {:ok, workspace, checkout} <- checkout_of(run),
         {:ok, task} <- task(opts[:task]),
         {:ok, landing_branch} <- landing_branch(workspace, checkout, opts[:base_branch]),
         :ok <- refuse_symbolic_branch(workspace, landing_branch),
         :ok <- default_branch_landing(landing_branch) do
      scope = task.scope

      lock(workspace, checkout, scope, run_id, fn ->
        land_checkout(workspace, checkout, run, task, landing_branch)
      end)
    end
  end

  # --- the pieces land/2 composes -----------------------------------------------------------

  defp landed_run(run_id) do
    case Ash.get(Harness.Execution.Run, run_id, actor: Identity.owner_actor()) do
      {:ok, %{status: :completed} = run} ->
        case accepted?(run) do
          true ->
            {:ok, run}

          {:error, reason} ->
            {:error, reason}

          false ->
            {:error,
             "run #{run_id} was not accepted: landing requires an acceptance recorded through the owner identity (decide :accept writes it, bound to the diff digest)"}
        end

      {:ok, %{status: status}} ->
        {:error, "run #{run_id} is #{status}, not completed"}

      {:error, _} ->
        {:error, "no run #{run_id}"}
    end
  end

  # A run the checks found met does NOT land on its own: a met verdict is evidence, and
  # the acceptance is the approval. The record is the vendor's: `accepted_at` is set and
  # `accepted_digest` is what `decide(:accept)` bound (the diff digest the caller read).
  # Until the owner's own terminal holds the person identity, the record says who acted
  # through the owner identity — it does not claim a person ran the command.
  defp accepted?(%{accepted_at: at, accepted_digest: digest} = run)
       when not is_nil(at) and is_binary(digest) do
    case Harness.Drive.diff(run.id) do
      {:ok, %{digest: ^digest}} ->
        true

      {:ok, %{digest: current}} ->
        {:error,
         "the accepted digest no longer matches: accepted #{digest}, the diff is now #{current}"}

      {:error, reason} ->
        {:error, "cannot read the accepted diff: #{inspect(reason)}"}
    end
  end

  defp accepted?(%{accepted_at: nil}), do: false
  defp accepted?(_run), do: false

  defp checkout_of(%{subject_type: type, subject_id: id} = run)
       when type in ["Harness.Mission.Workspace", "Elixir.Harness.Mission.Workspace"] do
    case Ash.get(Workspace, id, actor: Identity.owner_actor()) do
      {:ok, %{status: :ready} = workspace} ->
        if task_checkout?(workspace) do
          with {:ok, out} <- Checkout.git(workspace.path, ["rev-parse", workspace.base]) do
            {:ok, workspace,
             %{path: workspace.path, branch: workspace.branch, base: String.trim(out)}}
          else
            {:error, reason} -> {:error, "cannot read the base #{workspace.base}: #{reason}"}
          end
        else
          {:error, "#{workspace.path} is no task checkout"}
        end

      {:ok, %{status: status}} ->
        {:error, "the workspace is #{status}, not ready"}

      {:error, _} ->
        {:error, "no workspace for run #{run.id}"}
    end
  end

  defp checkout_of(_run), do: {:error, :no_workspace}

  defp task_checkout?(%{branch: branch}) when is_binary(branch),
    do: String.starts_with?(branch, Checkout.branch_prefix())

  defp task_checkout?(_workspace), do: false

  # The task is required: its scope is the landing's lock and its test is the gate.
  # A landing without its task would run no gate and write a skipped-gate receipt.
  defp task(nil),
    do: {:error, "landing requires the task text: its scope is the lock and its test is the gate"}

  defp task(text) when is_binary(text) do
    case Task.parse(text) do
      {:ok, task} -> {:ok, task}
      {:error, reasons} -> {:error, Enum.join(reasons, "; ")}
    end
  end

  # The checkout's base is a commit sha (Checkout.create cuts from HEAD); the landing branch is
  # the local branch that carries that commit (`--contains`, not `--points-at`: the common case
  # for a conflict is the base having moved on, and the change still belongs on the branch that
  # carries it). Zero or several candidates are refused: landing to a guess is how changes go
  # to the wrong place.
  defp landing_branch(workspace, checkout, nil) do
    case Checkout.git(workspace.path, ["branch", "--contains", checkout.base]) do
      {:ok, out} ->
        names =
          out
          |> String.split("\n", trim: true)
          # `*` marks the worktree's own branch, `+` one checked out in another worktree
          # (the repository's own checkout of the landing branch is exactly that).
          |> Enum.map(
            &(&1
              |> String.trim()
              |> String.trim_leading("* ")
              |> String.trim_leading("+ "))
          )
          |> Enum.reject(&(&1 == "" or String.starts_with?(&1, Checkout.branch_prefix())))

        case names do
          [branch] ->
            {:ok, branch}

          [] ->
            {:error,
             "no local branch carries the base " <> checkout.base <> "; name it with :base_branch"}

          many ->
            {:error,
             "several branches carry the base (" <>
               Enum.join(many, ", ") <>
               "); name one with :base_branch"}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp landing_branch(workspace, _checkout, name) when is_binary(name) do
    cond do
      String.trim(name) != name or name == "" ->
        {:error,
         "the landing branch name #{inspect(name)} is not a branch name (whitespace or empty)"}

      true ->
        case Checkout.git(workspace.path, ["check-ref-format", "--branch", name]) do
          {:ok, _} ->
            {:ok, name}

          {:error, _} ->
            {:error, "the landing branch name #{inspect(name)} is not a valid branch"}
        end
    end
  end

  # A symbolic branch (refs/heads/alias -> refs/heads/main) would let a landing
  # name a branch that resolves to another one: every name comparison (the
  # default-branch switch, the signed-acceptance requirement, the scope checks)
  # would compare "alias", and the ref write would move main. Refused outright;
  # the ref write also uses --no-deref so it can never follow a symbolic ref.
  defp refuse_symbolic_branch(workspace, landing_branch) do
    case Checkout.git(workspace.path, ["symbolic-ref", "-q", "refs/heads/" <> landing_branch]) do
      {:ok, target} ->
        {:error,
         "the landing branch #{landing_branch} is a symbolic ref to #{String.trim(target)} — " <>
           "land to a real branch"}

      {:error, _} ->
        :ok
    end
  end

  # The owner's flag: landing to the default branch is off by default and he turns
  # it on (HARNESS_LANDING_TO_MAIN=1, app env :harness, :landing_to_main). A landing
  # to any other branch is untouched. The review's posture: until findings 5-8 close,
  # main-bound work lands only by the owner's choice.
  defp default_branch_landing(landing_branch) do
    default = Application.get_env(:harness, :default_branch, "main")

    if landing_branch == default and not Application.get_env(:harness, :landing_to_main, false) do
      {:error,
       "landing to the default branch (" <>
         default <>
         ") is disabled by setting: the owner turns it on (HARNESS_LANDING_TO_MAIN=1); land to a task branch and merge"}
    else
      :ok
    end
  end

  # --- the lock -------------------------------------------------------------------------------

  # The lock is a row per landing run: base commit, scope, run id (the key). Another landing
  # is a conflict only when it is on the same base commit and its scope overlaps; disjoint
  # scopes land together, which is the acceptance's second clause. A landing never survives
  # the process that runs it, so rows are removed in `after` and nothing needs a sweeper.
  # The lock table lives in the supervision tree (`Harness.ToolCall.LandingLock`
  # owns it). The landing's own process never rescues around itself: a rescue
  # here ran a finished landing a second time and answered error while main
  # already carried the change (landing re-test, fault 3).
  defp lock(_workspace, checkout, scope, run_id, fun) do
    Harness.ToolCall.LandingLock.claim(checkout.base, scope, run_id, fun)
  end

  # --- the landing ---------------------------------------------------------------------------

  # The rebase happens in a THROWAWAY worktree of the accepted commit, never in
  # the task's own checkout (landing review follow-up): a landing that stops
  # after the rebase — gate red, base gate, setup failure, signature, a moved
  # branch, the owner's checkout in the way — used to leave the task worktree
  # on the rebased commit, after which the accepted digest no longer matched
  # and the run could not be accepted again. With the throwaway, the task's
  # checkout stays on its accepted commit whatever happens (a crash halfway
  # leaves only a land-gate-* directory under the drive's worktree root to
  # remove), and a second land/2 after the cause is fixed lands the same
  # accepted change. The gate runs in that same throwaway — the tree the
  # acceptance digested and the branch move carries.
  defp land_checkout(workspace, _checkout, run, task, landing_branch) do
    with :ok <- refuse_dirty(workspace),
         {:ok, accepted} <- accepted_commit(workspace),
         :ok <- accepted_head_matches(run, accepted),
         :ok <- refuse_empty_change(workspace, accepted),
         {:ok, fresh} <- fresh_base(workspace, landing_branch),
         :ok <- judging_test_unchanged(run, task),
         {:ok, common} <- common_dir(workspace),
         {:ok, scratch} <- worktree_at(String.trim(common), String.trim(accepted)) do
      try do
        with :ok <- rebase_scratch(workspace, scratch, fresh, run),
             {:ok, rebased} <- scratch_head(scratch),
             {:ok, gate_result} <- gate_in(scratch, task, fresh),
             {:ok, base_gate} <- gate_on_base(workspace, fresh, task) do
          merge(
            workspace,
            run,
            task,
            landing_branch,
            fresh,
            accepted,
            rebased,
            gate_result,
            base_gate,
            test_digest(task.test)
          )
        end
      after
        drop_worktree(String.trim(common), scratch)
      end
    end
  end

  defp scratch_head(scratch) do
    case Checkout.git(scratch, ["rev-parse", "HEAD"]) do
      {:ok, out} -> {:ok, String.trim(out)}
      {:error, reason} -> {:error, "cannot read the rebased commit: " <> reason}
    end
  end

  # The judging test is the task's own check command, bound at submit (the mission's
  # AC-check criterion carries it). If the command land/2 was handed differs from the
  # one the mission was defined with, the run would be judged by a different test than
  # the one it was submitted against — refused.
  defp judging_test_unchanged(run, task) do
    with {:ok, mission} <- mission_of(run) do
      submitted =
        mission.criteria
        |> Enum.flat_map(&Map.get(&1, "observe", []))
        |> Enum.find(%{"command" => nil}, &(&1["check"] == "task-test"))
        |> Map.get("command")

      if submitted == task.test,
        do: :ok,
        else:
          {:error,
           "the judging test changed between submit and land: submitted #{inspect(submitted)}, land was handed #{inspect(task.test)}"}
    end
  end

  defp mission_of!(run) do
    case mission_of(run) do
      {:ok, mission} -> mission
      _ -> nil
    end
  end

  defp mission_of(%{mission_id: mission_id}) when not is_nil(mission_id) do
    Ash.get(Harness.Execution.Mission, mission_id, actor: Identity.owner_actor())
  end

  defp mission_of(_run), do: {:error, "the run has no mission"}

  # Red on base: the judging test is run at the base commit, in a THROWAWAY worktree
  # of its own, and is expected to fail there. Green on base is recorded, not refused
  # — a test that passes without the change proves nothing, and the receipt says so.
  #
  # The throwaway worktree is the integrity fix (landing review finding 1): the base
  # run used to detach the task's own worktree and the checkout back was unchecked —
  # a test that wrote a file the change also commits left HEAD on the base, main
  # then moved to itself, the worktree was torn down, and land reported success
  # with a ran/red receipt while the work survived only on the task branch. A
  # separate worktree cannot strand the task's checkout, whatever the test leaves
  # behind; the worktree is removed before land/2 moves anything.
  defp gate_on_base(workspace, fresh, task) do
    with {:ok, common} <- common_dir(workspace),
         {:ok, base_dir} <- worktree_at(common, fresh) do
      # The worktree is removed whatever the gate did: a crash or a refusal
      # still leaves nothing behind (landing re-test, fault E).
      try do
        case base_gate_result(base_dir, task, workspace.path, fresh) do
          {:error, reason} ->
            {:error, "cannot run the judging test on the base: " <> reason}

          other ->
            {:ok, other}
        end
      after
        drop_worktree(common, base_dir)
      end
    else
      {:error, reason} -> {:error, "cannot run the judging test on the base: " <> reason}
    end
  end

  # A task with neither a test command nor an exunit check has no base reading at all.
  defp base_gate_result(dir, task, _workspace_path, fresh) do
    cond do
      is_nil(task.test) and is_nil(exunit_spec(task)) ->
        :skipped

      true ->
        # The task's own setup runs in the throwaway tree first (dependencies
        # fetched, the test environment built there), never a copy of the agent's
        # build: the agent can write to its _build and deps, so a copied build
        # could decide the gate (landing review, point 10). A setup failure is a
        # refusal, not a red.
        case setup_for_gate(dir, task) do
          :ok ->
            # The gate failing at the base is the red the design wants: it fails
            # without the change. Passing at the base is green — it proves nothing.
            # A command that could not RUN (exit 127: missing) is not a red; the
            # landing refuses rather than record a red nobody can trust.
            if is_binary(task.test) do
              case Setup.run(dir, task.test, Harness.Drive.Contract.default_timeout(),
                     env: gate_env(task)
                   ) do
                :ok ->
                  :green

                {:error, reason} ->
                  if String.contains?(reason, "exited 127") do
                    {:error, "the judging test could not run on the base (exit 127): " <> reason}
                  else
                    :red
                  end
              end
            else
              case exunit_gate_decision(dir, task, fresh) do
                {:in, _reason} ->
                  :green

                {:out, _reason} ->
                  :red

                {:unknown, reason} ->
                  {:error, "the ExUnit check could not decide on the base: " <> reason}
              end
            end

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  # The task's declared env names ride into both gate worktrees' setup and test
  # (`Harness.Drive.Task` `env:`), as they do into the done-condition's check.
  defp gate_env(task), do: Map.get(task, :env, []) |> List.wrap() |> Enum.filter(&is_binary/1)

  defp setup_for_gate(dir, task) do
    case Map.get(task, :setup) do
      %{command: command, timeout: timeout} ->
        case Setup.run(dir, command, timeout, env: gate_env(task)) do
          :ok -> :ok
          {:error, reason} -> {:error, "the task's setup failed in the gate worktree: " <> reason}
        end

      _ ->
        :ok
    end
  end

  defp common_dir(workspace) do
    case Checkout.git(workspace.path, ["rev-parse", "--path-format=absolute", "--git-common-dir"]) do
      {:ok, out} -> {:ok, String.trim(out)}
      {:error, reason} -> {:error, "cannot read the repository's common dir: #{reason}"}
    end
  end

  # Under the drive worktrees root (`Checkout.root/0` — the same directory the
  # task worktrees live under), NOT beside the common dir: beside `.git` is
  # inside the owner's checkout, where the gate worktree showed as untracked
  # work and a concurrent landing refused (landing re-test, fault E — an env
  # fallback made it host-dependent; the root is the one canonical source).
  defp worktree_at(common, commit) do
    dir =
      Path.join(
        Checkout.root(),
        "land-gate-" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
      )

    case Checkout.git(common, ["worktree", "add", "--detach", "--quiet", dir, commit]) do
      {:ok, _} ->
        _ = Harness.Execution.WorkspaceGit.remember(dir)
        {:ok, dir}

      {:error, reason} ->
        {:error, "cannot create the base worktree: #{reason}"}
    end
  end

  defp drop_worktree(common, dir) do
    case Checkout.git(common, ["worktree", "remove", "--force", dir]) do
      {:ok, _} ->
        Harness.Execution.WorkspaceGit.forget(dir)
        :ok

      {:error, reason} ->
        {:error, "cannot remove the base worktree #{dir}: #{reason}"}
    end
  end

  defp test_digest(nil), do: nil

  defp test_digest(command) when is_binary(command) do
    # Not a pipe: :crypto.hash's first argument is the type, never the data.
    Base.encode16(:crypto.hash(:sha256, command), case: :lower)
  end

  # The design's refusal: work that is not committed cannot be carried by a
  # rebase or a branch move, and a landing tears the worktree down — an
  # untracked file would be deleted with it. Refuse before anything moves.
  defp refuse_dirty(workspace) do
    # --untracked-files=all: a new folder holding only caches shows as
    # "?? secret/" without it, which the cache filter cannot recognise
    # (landing review, F).
    case Checkout.git(workspace.path, [
           "status",
           "--porcelain",
           "--untracked-files=all"
         ]) do
      {:ok, ""} ->
        :ok

      {:ok, listed} ->
        # Test-runner caches left by the run's own checks are not work: the
        # accept commit and the candidate tree exclude them (landing review,
        # point 11).
        files =
          listed
          |> String.split("\n", trim: true)
          |> Enum.reject(fn line ->
            Harness.Mission.Checks.cache_untracked?(
              String.slice(line, 0, 2),
              String.slice(line, 3..-1//1)
            )
          end)

        if files == [] do
          :ok
        else
          {:error,
           "uncommitted or untracked work in the workspace: " <>
             Enum.join(files, ", ") <>
             " — commit it before landing, or the landing would lose it"}
        end

      {:error, reason} ->
        {:error, "cannot read the workspace status: #{reason}"}
    end
  end

  # The commit the acceptance decision applied to: the run's head before the
  # rebase (the rebase preserves the tree, and moves the branch, not the work).
  defp accepted_commit(workspace) do
    case Checkout.git(workspace.path, ["rev-parse", "HEAD"]) do
      {:ok, sha} -> {:ok, String.trim(sha)}
      {:error, reason} -> {:error, "cannot read the accepted commit: #{reason}"}
    end
  end

  # The landing-time tree guard (review of #250): the worktree's HEAD must be
  # exactly the commit the acceptance made (recorded at decide, signed or
  # not). A commit added after acceptance — whatever its path, cache or not —
  # refuses here, before the rebase; a run accepted before the record existed
  # (or whose acceptance was refused) has nothing recorded and cannot land
  # until it is accepted again.
  defp accepted_head_matches(%{accepted_commit: nil}, _head) do
    {:error,
     "this run has no accepted commit recorded (accepted before records were kept, " <>
       "or the acceptance was refused at the tree guard) — it cannot land; accept is " <>
       "once per run, so start a new run for the change (or, when a landing ended in a " <>
       "conflict, land its continuation run)"}
  end

  defp accepted_head_matches(%{accepted_commit: stored}, head) do
    if String.trim(stored) == String.trim(head) do
      :ok
    else
      {:error,
       "the worktree's HEAD (#{String.trim(head)}) is not the accepted commit (" <>
         "#{String.trim(stored)}) — a commit was added or the history changed after " <>
         "acceptance; acceptance is once per run, so start a new run for the current " <>
         "change (a continuation run exists only after a landing conflict)"}
    end
  end

  defp refuse_empty_change(workspace, accepted) do
    with {:ok, accepted_tree} <- landing_tree(workspace, accepted),
         {:ok, base_tree} <- landing_tree(workspace, workspace.base) do
      if String.trim(accepted_tree) == String.trim(base_tree) do
        {:error, "no files changed: the accepted change has an empty tree and cannot land"}
      else
        :ok
      end
    else
      {:error, reason} -> {:error, reason}
    end
  end

  # The fresh base is the landing branch's current tip — the design's "rebase onto the fresh
  # default branch". The checkout's original base sha is only where the branch started; a base
  # that moved on must be rebased onto, not landed over.
  defp fresh_base(workspace, landing_branch) do
    case Checkout.git(workspace.path, ["rev-parse", "--verify", landing_branch]) do
      {:ok, out} -> {:ok, String.trim(out)}
      {:error, reason} -> {:error, "cannot read the base #{landing_branch}: #{reason}"}
    end
  end

  defp rebase_scratch(workspace, scratch, fresh, run) do
    # The same committer identity the accept commit carries (one shared list):
    # the harness makes the rebased commit on a host that has no git user
    # configured, so the rebase cannot depend on the machine's git config.
    case Checkout.git(scratch, Checkout.committer_args() ++ ["rebase", fresh]) do
      {:ok, _} ->
        :ok

      {:error, out} ->
        files =
          case Checkout.git(scratch, ["diff", "--name-only", "--diff-filter=U"]) do
            {:ok, listed} -> String.split(listed, "\n", trim: true)
            {:error, _} -> []
          end

        Checkout.git(scratch, ["rebase", "--abort"])

        if files == [] do
          # A rebase that failed without unmerged entries is not a conflict:
          # starting a continuation run for it would spend model turns on a git
          # failure. Refuse and carry git's own message instead.
          {:error, "the rebase could not run: " <> String.trim(out)}
        else
          start_continue(workspace, run.id, files, fresh)
        end
    end
  end

  # The design's narrow continue run: the ended run's conversation carries on in the same
  # workspace, told which files conflict and what the fresh base is; its tests decide the
  # outcome, and landing the resolution is a later land/2.
  defp start_continue(_workspace, run_id, files, fresh) do
    note =
      "Landing the change conflicted on: " <>
        Enum.join(files, ", ") <>
        ". Reapply the change onto " <> fresh <> " and keep the task's check passing."

    case Harness.Drive.continue(run_id, note: note) do
      {:ok, %{run_id: continue_run_id}} ->
        {:conflict, %{continue_run_id: continue_run_id, files: files}}

      {:error, reason} ->
        # The conflict is real either way; why no continuation could start travels with it.
        {:conflict, %{continue_run_id: nil, files: files, continue_refused: inspect(reason)}}
    end
  end

  # The gate runs in the throwaway tree of the rebased head (the caller's
  # scratch worktree): never in the agent's own worktree, and the tree it
  # judges is the one the acceptance digested and the branch move carries.
  defp gate_in(dir, task, fresh) do
    cond do
      is_binary(task.test) ->
        case setup_for_gate(dir, task) do
          :ok ->
            case Setup.run(dir, task.test, Harness.Drive.Contract.default_timeout(),
                   env: gate_env(task)
                 ) do
              :ok -> {:ok, :ran}
              {:error, reason} -> {:gate, %{reason: "the gate failed: " <> reason}}
            end

          {:error, reason} ->
            {:error, reason}
        end

      not is_nil(exunit_spec(task)) ->
        case setup_for_gate(dir, task) do
          :ok ->
            case exunit_gate_decision(dir, task, fresh) do
              {:in, _reason} -> {:ok, :ran}
              {:out, reason} -> {:gate, %{reason: "the gate failed: " <> reason}}
              {:unknown, reason} -> {:error, "the ExUnit check could not decide: " <> reason}
            end

          {:error, reason} ->
            {:error, reason}
        end

      true ->
        {:ok, :skipped}
    end
  end

  defp exunit_spec(task), do: Harness.Drive.Task.exunit_spec(task)

  # The task's ExUnit check in a gate worktree: the base commit's test tree with
  # the worktree's code. The decision is the same one the done-condition uses
  # (`AshAcceptance.AgentRun.Observe` on the check record): the named test (or
  # ac tag) decides, not the exit status of the whole file. `:in` is a pass,
  # `:out` is a failed named test, and `:unknown` (missing, skipped, unreadable,
  # a run that could not prepare) refuses the landing with the observation's
  # reason instead of recording a gate pass or a red nobody can trust.
  defp exunit_gate_decision(dir, task, base) do
    spec = task |> exunit_spec() |> Map.put("base", base)

    case Checks.run(dir, [spec]) do
      [%{} = check] ->
        observe_exunit(task, check)

      [] ->
        {:unknown, "the ExUnit check did not run"}

      other ->
        {:unknown, "the ExUnit check returned an unexpected result: #{inspect(other)}"}
    end
  end

  defp observe_exunit(task, check) do
    run =
      AshAcceptance.AgentRun.new!(%{
        "id" => "landing-gate",
        "agent" => "coder",
        "version" => "gate",
        "status" => "completed",
        "checks" => [Map.put(check, "environment", "test")]
      })

    fact =
      AshAcceptance.AgentRun.Observe.evaluate(
        "task-exunit",
        0,
        Harness.Drive.Task.exunit_observation(task),
        run
      )

    {fact.partition, to_string(fact.reason)}
  end

  # The merge moves the landing branch to the rebased head with `update-ref` in the common
  # repository: the branch may be checked out in the repository's own working tree, where a
  # fetch refuses, and on a forge this step is a push. It is a fast-forward by construction —
  # the head was rebased onto the base a step before.
  # The move is compare-and-swap on the branch: it goes to the rebased head
  # only if it is still where the rebase based it. A landing that raced
  # another mover fails here instead of landing over what moved — the
  # worktree is left alone, and a later land/2 re-reads and tries again.
  defp merge(
         workspace,
         run,
         task,
         landing_branch,
         fresh,
         accepted_commit,
         rebased,
         gate_result,
         base_gate,
         test_digest
       ) do
    with {:ok, common} <-
           Checkout.git(workspace.path, [
             "rev-parse",
             "--path-format=absolute",
             "--git-common-dir"
           ]),
         # The files the landing adds must not exist in a checked-out landing
         # branch's tree — before anything moves: after the move the stale
         # checkout lists them as deletions and the check would refuse every
         # landing (landing review, fault D; found in this fix's own suite).
         # The whole branch history is read, not just the last commit, and a
         # git failure is a refusal, never an empty list that reads as nothing
         # to protect (landing re-test, faults 2 and D).
         # What a sandbox check tested must be what the landing carries: the
         # candidate tree it recorded is compared with the tree about to move.
         # (The worktree checks re-run on the landing branch itself; this binds
         # only the sandbox evidence.)
         :ok <- sandbox_tested_the_tree(run, workspace, rebased),
         {:ok, added} <- added_paths(workspace, fresh, rebased),
         :ok <- refuse_stale_checkout(String.trim(common), landing_branch, added),
         {:ok, fingerprint} <- require_signed_acceptance(run, workspace, landing_branch, rebased),
         :ok <- refuse_overwrites(String.trim(common), landing_branch, added),
         {:ok, judged_files} <- judged_files_changed(workspace, task, fresh, rebased),
         :ok <- advance_branch(String.trim(common), landing_branch, rebased, fresh),
         # The receipt is written as soon as the branch moved: a landing whose
         # checkout sync fails afterwards still has its record (landing review,
         # fault F — main moved with no record).
         _receipt =
           receipt(
             run.id,
             accepted_commit,
             rebased,
             landing_branch,
             fresh,
             gate_result,
             base_gate,
             test_digest,
             fingerprint,
             judged_files
           ) do
      # The change is in the landing branch; the task's checkout is done. The
      # task branch still sits on the accepted commit (the rebase was in the
      # throwaway): point it at the landed commit so release sees no commits
      # ahead and deletes it with its worktree; the workspace row is torn down
      # after it.
      Checkout.git(String.trim(common), [
        "update-ref",
        "refs/heads/" <> workspace.branch,
        rebased
      ])

      Checkout.release(workspace.path, workspace.branch, rebased)
      Ash.update(workspace, %{}, action: :tear_down, actor: Identity.owner_actor())

      {:ok, %{run_id: run.id, commit: rebased, branch: landing_branch}}
    else
      {:moved, current} ->
        {:error,
         "the landing branch " <>
           landing_branch <>
           " moved while landing (now at " <>
           current <> "): re-read and land again"}

      {:error, reason} ->
        {:error, "cannot move " <> landing_branch <> " to the rebased head: " <> reason}
    end
  end

  # Landing review finding 2: `update-ref` moves a branch that the repository's own
  # working tree has checked out without touching that checkout, which then shows the
  # landed file as a staged deletion — an ordinary `commit -a` there removes the change
  # from the branch. Before anything moves: a checkout of the landing branch with local
  # changes refuses (the landing would sit behind it the moment they are committed);
  # a clean one is updated to the landed commit right after the move, which is what a
  # fast-forward pull would have done.
  # --ignored=matching with the landing's added paths as the pathspec: an ignored
  # file at a path the landing adds is invisible to plain status and the
  # fast-forward would overwrite it silently (landing re-test, fault D).
  defp refuse_stale_checkout(common, landing_branch, added) do
    with {:ok, dir} <- checkout_of_branch(common, landing_branch),
         {:ok, listed} <-
           Checkout.git(dir, ["status", "--porcelain", "--ignored=matching", "--"] ++ added) do
      if String.trim(listed) == "" do
        :ok
      else
        files = listed |> String.split("\n", trim: true) |> Enum.join(", ")

        {:error,
         "the landing branch " <>
           landing_branch <>
           " is checked out at " <>
           dir <>
           " with local changes (" <>
           files <>
           ") — commit, stash or move them first, or name another branch with :base_branch"}
      end
    else
      :none -> :ok
      {:error, reason} -> {:error, "cannot inspect the landing branch's checkout: " <> reason}
    end
  end

  # The worktree holding `landing_branch`, if any. `worktree list --porcelain` names one
  # worktree per block; the branch line is absent for a detached HEAD.
  defp checkout_of_branch(common, landing_branch) do
    with {:ok, out} <- Checkout.git(common, ["worktree", "list", "--porcelain"]) do
      out
      |> String.split("\n\n", trim: true)
      |> Enum.find_value(:none, fn block ->
        lines = String.split(block, "\n", trim: true)
        branch = lines |> Enum.find(&String.starts_with?(&1, "branch "))

        case branch do
          "branch refs/heads/" <> name when name == landing_branch ->
            worktree_line = lines |> Enum.find(&String.starts_with?(&1, "worktree "))
            {:ok, String.replace_prefix(worktree_line, "worktree ", "")}

          _ ->
            nil
        end
      end)
    end
  end

  # A file the landing adds must not exist in a checked-out landing branch's tree,
  # ignored or not: `status --porcelain` hides ignored files and any forced update
  # would overwrite them (landing review, fault D — the owner's ignored file lost
  # at a path the change adds). Checked before anything moves.
  defp refuse_overwrites(common, landing_branch, added) do
    with {:ok, dir} <- checkout_of_branch(common, landing_branch) do
      lost = Enum.filter(added, &File.exists?(Path.join(dir, &1)))

      if lost == [] do
        :ok
      else
        {:error,
         "the landing adds " <>
           Enum.join(lost, ", ") <>
           ", and the checkout of " <>
           landing_branch <>
           " already holds files there — move or delete them first"}
      end
    else
      :none -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # Every path the landing ADDS across the branch's whole history — the last
  # commit alone missed the run's earlier commits (landing re-test, fault 2) —
  # with --no-renames so a rename target counts as added, and -z so a quoted
  # path never garbles. A git failure here is a refusal, never an empty list
  # that reads as nothing to protect.
  defp added_paths(workspace, fresh, sha) do
    with {:ok, listed} <-
           Checkout.git(workspace.path, [
             "diff",
             "--name-only",
             "-z",
             "--no-renames",
             "--diff-filter=A",
             fresh,
             sha
           ]) do
      {:ok, String.split(listed, <<0>>, trim: true)}
    else
      {:error, reason} -> {:error, "cannot read the landing's added paths: " <> reason}
    end
  end

  # Landing to the default branch carries the owner's signature: the acceptance
  # row must exist, it must be the acceptance of THIS run's accepted digest,
  # THIS landing branch and THIS reviewed base (an older signature for another
  # version of the change, branch or base never applies), and the signature
  # must verify again over the row's own recorded text. Landing to any other
  # branch needs no signature. A base that moved does NOT refuse: the
  # signature covers the reviewed change and the base it was reviewed against,
  # the gate reruns on the rebased tree, and the receipt records the base the
  # landing rebased onto (review of #248, points 2 and 5).
  defp require_signed_acceptance(run, workspace, landing_branch, _sha) do
    default = Application.get_env(:harness, :default_branch, "main")

    if landing_branch == default do
      case Harness.Drive.AcceptanceSignature.config() do
        nil ->
          {:error,
           "landing to the default branch requires acceptance signing configuration — " <>
             "nothing lands to main without it"}

        _ ->
          row = Harness.Drive.Acceptance.for_run(run.id)

          if row == nil do
            {:error,
             "landing to the default branch requires the owner's signed acceptance — " <>
               "none is recorded (decide :accept with signature: writes one)"}
          else
            verify_recorded(row, run, workspace, landing_branch)
          end
      end
    else
      {:ok, nil}
    end
  end

  # The recorded acceptance must be this run's accepted digest, this landing
  # branch and this reviewed base; the signature then verifies over the row's
  # own recorded text. Answers {:ok, key_fingerprint} for the receipt.
  defp verify_recorded(row, run, workspace, landing_branch) do
    cond do
      not is_binary(run.accepted_digest) or row.digest != run.accepted_digest ->
        {:error,
         "the recorded acceptance binds digest #{row.digest}, but the run's accepted " <>
           "digest is #{inspect(run.accepted_digest)} — the signature must cover " <>
           "exactly the accepted change"}

      row.target_branch != landing_branch ->
        {:error,
         "the recorded acceptance is for landing to #{row.target_branch}, not " <>
           landing_branch}

      row.base_commit != workspace.base ->
        {:error,
         "the recorded acceptance is against base #{row.base_commit}, but the run's " <>
           "workspace was based on #{workspace.base}"}

      true ->
        text =
          Harness.Drive.AcceptanceSignature.text(
            Harness.Drive.AcceptanceSignature.repo_identity(workspace),
            run.id,
            row.digest,
            landing_branch,
            row.base_commit
          )

        case Harness.Drive.AcceptanceSignature.verify(
               text,
               row.signature,
               acceptance_principal(row)
             ) do
          {:ok, fingerprint} -> {:ok, fingerprint}
          {:error, reason} -> {:error, "the recorded acceptance did not verify: " <> reason}
        end
    end
  end

  defp acceptance_principal(_row) do
    case Harness.Drive.AcceptanceSignature.config() do
      %{principal: p} -> p
      _ -> "owner"
    end
  end

  # Move the landing branch to the rebased head. Nobody holds the branch:
  # compare-and-swap the ref (`update-ref` with the expected old value — it
  # applies only when the branch still sits where the rebase based it; a landing
  # that raced another mover fails here instead of landing over what moved). The
  # owner's own working tree holds it: fast-forward in place — the ref and the
  # tree move together, and a `reset --hard` afterwards would be a no-op with a
  # stale tree (landing review, fault D's lost file). The ff-only merge is its
  # own compare-and-swap: it refuses unless the branch is still where the rebase
  # based it.
  # A sandbox check records the tree it tested (`tested_tree`). The landing must
  # carry that tree: evidence of a test on a different state is not evidence for
  # this landing. No sandbox checks — no constraint.
  # What a sandbox check tested must be what the landing carries: the evidence
  # row's sandbox records name the tree they tested, and the landing refuses to
  # carry a different one. Compared with what the mission DECLARES, not only
  # with what was recorded: a declared sandbox check with no record — or a
  # record without a tested tree — refuses too, because a lost row must never
  # read as no constraint (review of #245). A rebase onto a moved base changes
  # the tree by design: the refusal says the check has to run again, which the
  # run's next done-condition evaluation does.
  defp sandbox_tested_the_tree(run, workspace, sha) do
    mission = mission_of!(run)
    declared = declared_sandbox_specs(mission)
    row = Harness.Mission.Evidence.latest(run.id)

    recorded =
      case row do
        nil -> []
        row -> Enum.filter(row.checks || [], &(&1["kind"] == "sandbox"))
      end

    with_trees = Enum.filter(recorded, &is_binary(&1["sandbox"]["tested_tree"]))

    cond do
      declared == [] and recorded == [] ->
        :ok

      recorded == [] ->
        {:error,
         "the mission declares a sandbox check and no evidence row records one — " <>
           "it has to run again: the run's next done-condition evaluation runs it"}

      length(with_trees) < length(recorded) ->
        {:error,
         "a sandbox record names no tested tree — it has to run again: the run's " <>
           "next done-condition evaluation runs it"}

      true ->
        # A tree that cannot be read is a refusal too, never a MatchError.
        case landing_tree(workspace, sha) do
          {:ok, carried} ->
            stale = Enum.filter(with_trees, &(&1["sandbox"]["tested_tree"] != carried))

            if stale == [] do
              :ok
            else
              trees = stale |> Enum.map(& &1["sandbox"]["tested_tree"]) |> Enum.uniq()

              {:error,
               "a sandbox check tested a different tree than the landing carries (" <>
                 Enum.join(trees, ", ") <>
                 " vs " <>
                 carried <>
                 ") — it has to run " <>
                 "again: the run's next done-condition evaluation runs it"}
            end

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  defp landing_tree(workspace, sha) do
    case Checkout.git(workspace.path, ["rev-parse", String.trim(sha) <> "^{tree}"]) do
      {:ok, out} -> {:ok, String.trim(out)}
      {:error, reason} -> {:error, "cannot read the landing's tree: " <> reason}
    end
  end

  # The mission's own declared sandbox checks (`Harness.Mission.Catalogue`): from the
  # catalogue item's checks when it names one, and from the criteria's `sandbox`
  # observations, which is how an ad-hoc Drive task declares one (`Harness.Drive.Task`).
  defp declared_sandbox_specs(nil), do: []

  defp declared_sandbox_specs(mission) do
    item_specs =
      case Catalogue.item(mission.goal_item) do
        {:ok, item} -> Catalogue.checks_for(item[:checks] || [], mission.criteria || [])
        _ -> []
      end

    (item_specs ++ Catalogue.checks_from_criteria(mission.criteria || []))
    |> Enum.filter(&(&1["kind"] == "sandbox"))
  end

  defp advance_branch(common, landing_branch, sha, fresh) do
    case checkout_of_branch(common, landing_branch) do
      :none ->
        move_branch(common, landing_branch, sha, fresh)

      {:ok, dir} ->
        case Checkout.git(dir, ["merge", "--ff-only", sha]) do
          {:ok, _} ->
            :ok

          {:error, reason} ->
            # A moved branch is the compare-and-swap's refusal, whatever git said
            # about the merge (a racer's unrelated commit reads as unrelated
            # histories): the branch is not where the rebase based it.
            case Checkout.git(common, ["rev-parse", "--verify", "refs/heads/" <> landing_branch]) do
              {:ok, current} ->
                current = String.trim(current)

                if current != fresh do
                  {:moved, current}
                else
                  {:error, String.trim(reason)}
                end

              _ ->
                {:error, String.trim(reason)}
            end
        end
    end
  end

  # git update-ref's third argument is the expected old value: the write
  # applies only when the branch still sits where the rebase based it.
  defp move_branch(common, landing_branch, sha, fresh) do
    case Checkout.git(common, [
           "update-ref",
           "--no-deref",
           "refs/heads/" <> landing_branch,
           sha,
           fresh
         ]) do
      {:ok, _} ->
        :ok

      {:error, _} ->
        case Checkout.git(common, ["rev-parse", "--verify", "refs/heads/" <> landing_branch]) do
          {:ok, current} -> {:moved, String.trim(current)}
          {:error, _} -> {:moved, "(gone)"}
        end
    end
  end

  @spec receipt(
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          atom(),
          atom(),
          String.t() | nil,
          String.t() | nil,
          String.t() | nil
        ) ::
          Ash.Resource.record()
  # The receipt is written once, at create: it carries the signing fingerprint
  # (read from the recorded acceptance, never updated afterwards), the base the
  # landing rebased onto, and any changed file the judging command names, so a
  # reader sees at a glance what the test runs on (review of #248, 4, 5 and 13).
  defp receipt(
         run_id,
         accepted_commit,
         landed_commit,
         branch,
         rebased_onto,
         gate_result,
         base_gate,
         test_digest,
         signature_fingerprint,
         judged_files_changed
       ) do
    Ash.create!(
      Harness.Drive.Landing,
      %{
        run_id: run_id,
        accepted_commit: accepted_commit,
        landed_commit: landed_commit,
        branch: branch,
        rebased_onto: rebased_onto,
        gate: to_string(gate_result),
        base_gate: to_string(base_gate),
        test_digest: test_digest,
        signature_fingerprint: signature_fingerprint,
        judged_files_changed: judged_files_changed
      },
      domain: Harness.Domain,
      authorize?: false
    )
  end

  # Changed files (base tree against the landing tree) that the judging command
  # names as paths: the run editing its own judge is IN the reviewed diff, and
  # the receipt names it (landing review, case E / K2 — the person saw it; the
  # receipt makes it impossible to miss).
  # {:ok, "a, b"} | {:ok, nil} | {:error, reason}. A git error REFUSES the
  # landing: "could not read the changed files" must never read as "the run
  # changed nothing the judge names" (review of #248, point C).
  defp judged_files_changed(workspace, task, base, head) do
    named = task |> Map.get(:test) |> judging_named_paths() |> MapSet.new()

    if MapSet.size(named) == 0 do
      {:ok, nil}
    else
      case Checkout.git(workspace.path, [
             "diff",
             "--name-only",
             "--no-renames",
             "-z",
             base <> ".." <> head
           ]) do
        {:ok, out} ->
          changed = out |> String.split("\0", trim: true) |> MapSet.new()

          files =
            changed
            |> MapSet.intersection(named)
            |> MapSet.to_list()
            |> Enum.sort()

          {:ok, if(files == [], do: nil, else: Enum.join(files, ", "))}

        {:error, reason} ->
          {:error,
           "cannot read the changed files for the receipt (judging files named by the test): " <>
             reason}
      end
    end
  end

  defp judging_named_paths(task) when is_binary(task) do
    Regex.scan(
      ~r{[A-Za-z0-9._][A-Za-z0-9._/-]*\.(ex|exs|sh|py|js|ts|json|yaml|yml|toml|lock)},
      task
    )
    |> Enum.map(fn [p | _] -> p end)
    |> Enum.uniq()
  end

  defp judging_named_paths(_task), do: []
end
