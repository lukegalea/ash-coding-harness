# SPDX-FileCopyrightText: 2026 Luke Galea
#
# SPDX-License-Identifier: MIT
defmodule Harness.Mission.Sandbox.Fake do
  @moduledoc """
  The local stand-in for the sandbox runner: it honours the contract's shape —
  clone from the bundle (which proves the commit rather than trusting the caller's
  tree), check out the requested commit, run only a *named* check's command from
  `:harness, :sandbox_checks`, write one result, destroy the checkout — so the
  adapter's mapping is exercised end to end before a real runner exists.

  What it does not pretend to be: isolation. It runs on the host, without gVisor,
  and its limits are the local ones. It exists so no lane wires against the real
  transport's address before the owner's key is enabled.
  """

  @behaviour Harness.Mission.Sandbox.Transport

  @impl true
  def submit(request) do
    command = Harness.Mission.Sandbox.checks()[request["check"]]

    if command do
      with {:ok, dir} <- clone_from_bundle(request),
           {:ok, result} <- run(dir, request, command) do
        destroy(dir)
        {:ok, Map.put(result, "destroyed", true)}
      else
        {:error, reason} = error ->
          IO.warn("sandbox fake refused: #{inspect(reason)}")
          error
      end
    else
      {:error, {:unknown_check, request["check"]}}
    end
  end

  defp clone_from_bundle(request) do
    dir = Path.join(System.tmp_dir!(), "sandbox-fake-" <> request["request_id"])

    case System.cmd("git", ["clone", "--quiet", request["bundle"], dir], stderr_to_stdout: true) do
      {_, 0} ->
        case System.cmd("git", ["-C", dir, "checkout", "--quiet", "--detach", request["commit"]],
               stderr_to_stdout: true
             ) do
          {_, 0} -> {:ok, dir}
          {out, _} -> {:error, {:commit_mismatch, String.trim(out)}}
        end

      {out, _} ->
        {:error, {:bad_source, String.trim(out)}}
    end
  end

  defp run(dir, request, command) do
    deadline = min(request["deadline_s"] || 900, 3600)

    full =
      "cd #{AshAgentTools.Kit.shq(dir)} 2>/dev/null && timeout -k 10 #{deadline} sh -c " <>
        AshAgentTools.Kit.shq(command) <> " 2>&1"

    # Diagnostic: the clone's shape travels with a failure, so a host-specific
    # miss (a checkout that did not take, a cwd that did not change) is visible
    # in the record instead of guessed at.
    {preflight, _} =
      System.cmd("/bin/sh", ["-c", "pwd && ls mix.exs 2>&1"], cd: dir, stderr_to_stdout: true)

    case System.cmd("/bin/sh", ["-c", full], env: Harness.Mission.Checks.child_env()) do
      {_out, 124} ->
        {:ok,
         %{
           "state" => "timed_out",
           "exit_code" => nil,
           "log" => %{},
           "runtime" => "local",
           "image" => "fake"
         }}

      {out, code} ->
        report = Harness.Tools.TestReport.parse(out)
        passed = code == 0 and report.summary_found and report.total >= 1 and report.failed == 0

        {:ok,
         %{
           "state" => if(passed, do: "passed", else: "failed"),
           "exit_code" => code,
           "reported" =>
             if(report.summary_found,
               do: %{"tests" => report.total, "failures" => report.failed},
               else: %{}
             ),
           "log" => %{
             "head" => "preflight: " <> preflight <> "\n" <> first(out, 4000),
             "tail" => last(out, 4000),
             "bytes" => byte_size(out)
           },
           "runtime" => "local",
           "image" => "fake"
         }}
    end
  end

  defp first(text, n) when byte_size(text) <= n, do: text
  defp first(text, n), do: binary_part(text, 0, n)

  defp last(text, n) when byte_size(text) <= n, do: ""
  defp last(text, n), do: binary_part(text, byte_size(text) - n, n)

  defp destroy(dir), do: File.rm_rf!(dir)
end
