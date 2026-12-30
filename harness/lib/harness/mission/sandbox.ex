# SPDX-FileCopyrightText: 2026 Luke Galea
#
# SPDX-License-Identifier: MIT
defmodule Harness.Mission.Sandbox do
  @moduledoc """
  The sandbox runner as a second backend for a named check — the transport
  (`Harness.Mission.Sandbox.Transport`) speaks the runner's contract (schema 2):
  one request carrying the source as a git bundle, the commit the bundle proves,
  a named check, and a deadline; one result written after the sandbox is gone.

  **Evidence, not approval.** Candidate code runs beside the test reporter and
  can forge it, so a sandbox pass protects the *test*, not the verdict — every
  record from here carries `"evidence" => "sandbox"`. Against hostile code no
  field from inside can be trusted; against a buggy or misled agent it is the
  difference between a checked claim and a bare one.

  The transport is pluggable by config (`:harness, :sandbox_transport`, default
  `Harness.Mission.Sandbox.Fake`). The fake executes locally — a clone from the
  bundle, the named check's command, the same cleanup — so the adapter's mapping
  is proven end to end before a real runner exists. A bundle over the contract's
  64 MiB is refused, and a refused or errored check is left out of the records
  (the Checks convention: missing is unknown, and unknown never passes).
  """

  @max_bundle_bytes 64 * 1024 * 1024
  @request_hex 32

  @doc "The transport module the adapter speaks through."
  @spec transport() :: module()
  def transport,
    do: Application.get_env(:harness, :sandbox_transport, Harness.Mission.Sandbox.Fake)

  @doc "The named checks the transport may run, as `%{\"name\" => command}`."
  @spec checks() :: %{String.t() => String.t()}
  def checks, do: Application.get_env(:harness, :sandbox_checks, %{})

  @doc """
  Run named sandbox check `spec` (`"check"`, optional `"deadline_s"`) against the
  commit `worktree`'s HEAD proves. Returns the check record in `Harness.Mission.Checks`
  shape — with the sandbox state and `evidence: sandbox` — or `nil` when the check
  cannot be run (the convention: left out is unknown, and unknown never passes).
  """
  @spec run_check(String.t(), map()) :: map() | nil
  def run_check(worktree, %{"check" => name} = spec) when is_binary(name) do
    command = checks()[name] || return_unknown(name)

    with {:ok, commit} <- head_commit(worktree),
         {:ok, bundle} <- bundle(worktree),
         {:ok, request} <- request(commit, bundle, name, spec),
         {:ok, result} <- transport().submit(request),
         record when record != nil <- record(spec, command, result, commit) do
      record
    else
      {:error, reason} ->
        IO.warn("sandbox check #{inspect(name)} not run: #{inspect(reason)}")
        nil
    end
  end

  def run_check(_worktree, _spec), do: nil

  defp return_unknown(name), do: {:error, "no sandbox check named #{inspect(name)}"}

  defp head_commit(worktree) do
    case System.cmd("git", ["-C", worktree, "rev-parse", "HEAD"], stderr_to_stdout: true) do
      {sha, 0} -> {:ok, String.trim(sha)}
      {out, _} -> {:error, "cannot read HEAD: #{String.trim(out)}"}
    end
  end

  # The bundle carries the branch's whole history (the contract's choice: it is a
  # package's 125 KiB, and a checkout proves the commit rather than asserting it).
  defp bundle(worktree) do
    file = Path.join(System.tmp_dir!(), "sandbox-bundle-" <> random_hex(8) <> ".bundle")

    # A bare SHA refuses to bundle ("empty bundle"); `--all` carries every ref —
    # the branch's whole history as the contract wants, with the 64 MiB cap on top.
    case System.cmd("git", ["-C", worktree, "bundle", "create", file, "--all"],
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
            {:error, inspect(e)}
        end

      {out, _} ->
        File.rm(file)
        {:error, "git bundle failed: #{String.trim(out)}"}
    end
  end

  defp request(commit, bundle, name, spec) do
    deadline = spec["deadline_s"] || 900

    if is_integer(deadline) and deadline in 1..3600 do
      {:ok,
       %{
         "request_id" => random_hex(@request_hex),
         "commit" => commit,
         "source_sha256" => source_sha(bundle),
         "bundle" => bundle,
         "check" => name,
         "deadline_s" => deadline
       }}
    else
      {:error, "deadline_s must be whole seconds, 1 to the check's maximum"}
    end
  end

  defp source_sha(bundle) do
    case File.read(bundle) do
      {:ok, bytes} -> Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
      _ -> ""
    end
  end

  # The runner's states mapped onto the Checks record: `passed` needs exit 0 AND a
  # report naming at least one passed test and none failed — missing evidence is
  # never a pass. `error` and every refused kind leave the check out (unknown).
  defp record(spec, _command, result, commit) do
    state = result["state"]

    case state do
      s when s in ["passed", "failed"] ->
        %{
          "id" => spec["id"],
          "kind" => "sandbox",
          "command" =>
            "sandbox:#{result["check"] || spec["check"]}@#{String.slice(commit, 0, 12)}",
          "exit" => if(state == "passed", do: 0, else: result["exit_code"] || 1),
          "output" => log_of(result),
          "evidence" => "sandbox",
          "sandbox" => %{
            "state" => state,
            "runtime" => result["runtime"],
            "image" => result["image"],
            "reported" => result["reported"] || %{},
            "destroyed" => result["destroyed"]
          }
        }

      _ ->
        # timed_out, resource_exceeded, cancelled, error, refused: no verdict on the
        # candidate, so the check is left out and the observation is unknown.
        IO.warn("sandbox check produced no verdict: #{state} #{inspect(result["error"])}")
        nil
    end
  end

  defp log_of(result) do
    log = result["log"] || %{}

    case {log["head"], log["tail"], log["bytes"]} do
      {nil, nil, _} ->
        ""

      {head, tail, bytes} ->
        String.trim_trailing(head || "") <>
          "\n…[truncated " <>
          to_string(bytes || 0) <> " bytes]…\n" <> String.trim_trailing(tail || "")
    end
  end

  defp random_hex(bytes), do: Base.encode16(:crypto.strong_rand_bytes(bytes), case: :lower)
end
