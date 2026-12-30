# SPDX-FileCopyrightText: 2026 Luke Galea
#
# SPDX-License-Identifier: MIT
defmodule Harness.Mission.Sandbox do
  @moduledoc """
  The sandbox runner as a second backend for a named check — the transport
  (`Harness.Mission.Sandbox.Transport`) speaks the runner's contract (schema 2):
  one request carrying the source as a git bundle, the commit the bundle proves,
  a named check, and a deadline; one result written after the sandbox is gone.

  **The candidate is the change, not the base.** The done-condition runs while
  the run's edits are still uncommitted, so the adapter first builds a candidate
  commit from the worktree — a private index (`GIT_INDEX_FILE`), `write-tree`,
  `commit-tree` on HEAD, a private ref — without touching the agent's index or
  branch. The bundle carries that commit; the check record carries the tree it
  tested, so an acceptance can be compared with what was tested.

  **Evidence, not approval.** Candidate code runs beside the test reporter and
  can forge it, so a sandbox pass protects the *test*, not the verdict. The
  record's `evidence` names the transport's class (`sandbox` for a real runner;
  a local stand-in names itself) — and with no transport configured the check
  is left out entirely: a fake running candidate code on the host is not
  sandbox evidence.

  The runner owns the list of checks: an unknown name comes back as
  `unknown_check` and the check is left out (the Checks convention: missing is
  unknown, and unknown never passes).
  """

  @max_bundle_bytes 64 * 1024 * 1024
  @request_bytes 16

  @doc """
  The transport the adapter speaks through, or `nil` when none is configured.
  With no transport there is no sandbox: checks are left out, not faked.
  """
  @spec transport() :: module() | nil
  def transport, do: Application.get_env(:harness, :sandbox_transport)

  @doc """
  Run named sandbox check `spec` (`"check"`, optional `"deadline_s"`) against a
  candidate commit built from `worktree`'s current state. Returns the check
  record in `Harness.Mission.Checks` shape — with the sandbox state, the tested
  tree, and the transport's evidence class — or `nil` when the check cannot be
  run: no transport, an unknown check name, a refusal, or an error.
  """
  @spec run_check(String.t(), map()) :: map() | nil
  def run_check(worktree, %{"check" => name} = spec) when is_binary(name) do
    transport = transport()

    if transport do
      do_run_check(transport, worktree, spec)
    else
      IO.warn("sandbox check #{inspect(name)} not run: no sandbox transport configured")
      nil
    end
  end

  def run_check(_worktree, _spec), do: nil

  defp do_run_check(transport, worktree, %{"check" => name} = spec) do
    with {:ok, _commit} <- head_commit(worktree),
         {:ok, candidate} <- candidate_commit(worktree),
         {:ok, bundle} <- bundle(worktree, candidate.ref),
         # The request names the CANDIDATE commit, not HEAD: the bundle proves
         # the change, and the check runs against it.
         {:ok, request} <- request(request_id(), candidate.sha, bundle, name, spec),
         # The contract's request carries only its fields; the cleanup paths stay
         # here. Everything is removed whatever the transport did.
         {:ok, result} <-
           submit_and_cleanup(transport, request, candidate, worktree),
         :ok <- matches_request(result, request) do
      record(result, request, transport, spec, candidate)
    else
      {:error, reason} ->
        IO.warn("sandbox check #{inspect(name)} not run: #{inspect(reason)}")
        nil
    end
  end

  # The result must answer THIS request: its id, its commit, its check.
  defp submit_and_cleanup(transport, request, candidate, worktree) do
    try do
      transport.submit(request)
    after
      File.rm(request["bundle"])
      File.rm(candidate.index)
      drop_ref(worktree, candidate.ref)
    end
  end

  defp matches_request(result, request) do
    for {field, want} <- [
          {"request_id", request["request_id"]},
          {"commit", request["commit"]},
          {"check", request["check"]}
        ],
        result[field] != want do
      {:error, "#{field}: sent #{inspect(want)}, result says #{inspect(result[field])}"}
    end
    |> case do
      [] -> :ok
      problems -> {:error, hd(problems)}
    end
  end

  defp record(result, request, transport, spec, candidate) do
    state = result["state"]

    case state do
      s when s in ["passed", "failed"] ->
        %{
          "id" => spec["id"],
          "kind" => "sandbox",
          "command" =>
            "sandbox:#{result["check"] || request["check"]}@#{String.slice(request["commit"], 0, 12)}",
          "exit" => if(state == "passed", do: 0, else: result["exit_code"] || 1),
          "output" => log_of(result),
          "evidence" => transport.evidence(),
          "sandbox" => %{
            "state" => state,
            "runtime" => result["runtime"],
            "image" => result["image"],
            "reported" => result["reported"] || %{},
            "destroyed" => result["destroyed"],
            "check_sha256" => result["check_sha256"],
            "tested_tree" => candidate.tree,
            "request_id" => request["request_id"]
          }
        }

      _ ->
        # timed_out, resource_exceeded, cancelled, error: no verdict on the
        # candidate, so the check is left out and the observation is unknown.
        IO.warn("sandbox check produced no verdict: #{state} #{inspect(result["error"])}")
        nil
    end
  end

  # Over SSH the log is only its size and hash: say so, so an empty string does
  # not read as "no output".
  defp log_of(%{"log" => log}) when is_map(log) do
    case {log["head"], log["tail"]} do
      {nil, nil} ->
        if is_integer(log["bytes"]) or is_binary(log["sha256"]) do
          "log not fetched (#{log["bytes"] || "?"} bytes, sha256 #{log["sha256"] || "?"})"
        else
          ""
        end

      _ ->
        ((log["head"] || "") <>
           "\n…[truncated " <>
           to_string(log["bytes"] || 0) <>
           " bytes]…\n" <>
           (log["tail"] || ""))
        |> String.trim_trailing()
    end
  end

  defp log_of(_), do: ""

  # --- the candidate commit ---------------------------------------------------

  # A commit of the worktree's current state — uncommitted edits included — built
  # on a private index and named by a private ref. The agent's index and branch
  # are untouched.
  defp candidate_commit(worktree) do
    index = Path.join(System.tmp_dir!(), "sandbox-index-" <> random_hex(8))
    env = %{"GIT_INDEX_FILE" => index}
    hex = random_hex(8)
    ref = "refs/sandbox/" <> hex

    with {:ok, _} <- git_env(worktree, env, ["read-tree", "HEAD"]),
         {:ok, _} <- git_env(worktree, env, ["add", "-A"]),
         {:ok, tree} <- git_env_out(worktree, env, ["write-tree"]),
         # The identity flags: a runner host's git may have none, and commit-tree
         # would refuse without them.
         {:ok, sha} <-
           git_env_out(worktree, env, [
             "-c",
             "user.name=harness-sandbox",
             "-c",
             "user.email=harness-sandbox@invalid",
             "commit-tree",
             tree,
             "-p",
             "HEAD",
             "-m",
             "sandbox candidate " <> hex
           ]),
         {:ok, _} <- git_env(worktree, env, ["update-ref", ref, sha]) do
      {:ok, %{sha: String.trim(sha), tree: String.trim(tree), ref: ref, index: index}}
    else
      {:error, reason} -> {:error, "cannot build the candidate commit: #{reason}"}
    end
  end

  defp drop_ref(worktree, ref) do
    System.cmd("git", ["-C", worktree, "update-ref", "-d", ref], stderr_to_stdout: true)
    :ok
  end

  # --- the request ------------------------------------------------------------

  defp head_commit(worktree) do
    case System.cmd("git", ["-C", worktree, "rev-parse", "HEAD"], stderr_to_stdout: true) do
      {sha, 0} -> {:ok, String.trim(sha)}
      {out, _} -> {:error, "cannot read HEAD: #{String.trim(out)}"}
    end
  end

  # The bundle carries the candidate ref only — not the repository's other
  # branches, stashes or local state.
  defp bundle(worktree, ref) do
    file = Path.join(System.tmp_dir!(), "sandbox-bundle-" <> random_hex(8) <> ".bundle")

    case System.cmd("git", ["-C", worktree, "bundle", "create", file, ref],
           stderr_to_stdout: true
         ) do
      {_, 0} ->
        case File.stat(file) do
          {:ok, %{size: size}} when size <= @max_bundle_bytes ->
            {:ok, file}

          {:ok, %{size: size}} ->
            File.rm(file)
            {:error, "the source bundle is #{size} bytes, over the contract's 64 MiB"}

          e ->
            File.rm(file)
            {:error, inspect(e)}
        end

      {out, _} ->
        File.rm(file)
        {:error, "git bundle failed: #{String.trim(out)}"}
    end
  end

  defp request(request_id, commit, bundle, name, spec) do
    deadline = spec["deadline_s"] || 900

    if is_integer(deadline) and deadline in 1..3600 do
      with {:ok, source_sha} <- source_sha(bundle) do
        {:ok,
         %{
           "request_id" => request_id,
           "commit" => commit,
           "source_sha256" => source_sha,
           "bundle" => bundle,
           "check" => name,
           "deadline_s" => deadline
         }}
      end
    else
      {:error, "deadline_s must be whole seconds, 1 to the check's maximum"}
    end
  end

  # A read failure is an error, not an empty hash: the runner verifies the source
  # against it.
  defp source_sha(bundle) do
    case File.read(bundle) do
      {:ok, bytes} ->
        {:ok, Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)}

      e ->
        {:error, "cannot read the bundle for its hash: #{inspect(e)}"}
    end
  end

  # The contract's request_id is 32 hex digits: 16 bytes.
  defp request_id, do: random_hex(@request_bytes)

  defp random_hex(bytes), do: Base.encode16(:crypto.strong_rand_bytes(bytes), case: :lower)

  defp git_env(worktree, env, args) do
    case System.cmd("git", ["-C", worktree | args], env: env, stderr_to_stdout: true) do
      {_, 0} -> {:ok, nil}
      {out, _} -> {:error, String.trim(out)}
    end
  end

  defp git_env_out(worktree, env, args) do
    case System.cmd("git", ["-C", worktree | args], env: env, stderr_to_stdout: true) do
      {out, 0} -> {:ok, String.trim(out)}
      {out, _} -> {:error, String.trim(out)}
    end
  end
end
