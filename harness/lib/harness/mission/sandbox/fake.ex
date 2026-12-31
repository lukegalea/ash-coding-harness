# SPDX-FileCopyrightText: 2026 Luke Galea
#
# SPDX-License-Identifier: MIT
defmodule Harness.Mission.Sandbox.Fake do
  @moduledoc """
  The local stand-in for the sandbox runner — FOR TESTS ONLY; it is never the
  default transport, and its results carry evidence `local-fake`, because
  running candidate code on the host is not sandbox evidence.

  It honours the contract's shape: clone from the bundle (which proves the
  commit rather than trusting the caller's tree), check out the requested
  commit, run only a *named* check's command from `:harness, :sandbox_checks`
  (the runner owns the check list; the fake keeps its own here), write one
  result, destroy the checkout.
  """

  @behaviour Harness.Mission.Sandbox.Transport

  @impl true
  def evidence, do: "local-fake"

  @impl true
  def submit(request) do
    # The fake keeps its own named-check list: the runner owns the real one.
    command = Application.get_env(:harness, :sandbox_checks, %{})[request["check"]]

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

    # A plain `clone` fetches only the bundle's HEAD branch; the candidate ref
    # would not arrive. Fetch every ref, then check out the requested commit.
    with {_, 0} <- System.cmd("git", ["init", "-q", dir]),
         {_, 0} <-
           System.cmd("git", ["-C", dir, "fetch", "--quiet", request["bundle"], "refs/*:refs/*"],
             stderr_to_stdout: true
           ),
         {_, 0} <-
           System.cmd(
             "git",
             ["-C", dir, "checkout", "-f", "--quiet", "--detach", request["commit"]],
             stderr_to_stdout: true
           ) do
      {:ok, dir}
    else
      {out, _} -> {:error, {:bad_source, String.trim(out)}}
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
    preflight_cmd =
      "cd #{AshAgentTools.Kit.shq(dir)} 2>/dev/null && timeout -k 10 15 sh -c " <>
        AshAgentTools.Kit.shq("pwd && ls mix.exs 2>&1") <> " 2>&1"

    {preflight, _} =
      System.cmd("/bin/sh", ["-c", preflight_cmd],
        env: Harness.Execution.ChildEnv.for_child(closed_view: false),
        stderr_to_stdout: true
      )

    case System.cmd("/bin/sh", ["-c", full],
           env: Harness.Execution.ChildEnv.for_child(closed_view: false)
         ) do
      {_out, 124} ->
        {:ok,
         %{
           "state" => "timed_out",
           "exit_code" => nil,
           "check" => request["check"],
           "request_id" => request["request_id"],
           "commit" => request["commit"],
           "check_sha256" => check_sha(command),
           "log" => %{},
           "runtime" => "local",
           "image" => "fake"
         }}

      {out, code} ->
        report = Harness.Tools.TestReport.parse(out)

        # The contract's pass rule, on the runner's reported shape: exit 0 AND a
        # well-formed report with at least one passed test and none failed.
        passed = code == 0 and report.summary_found and report.total >= 1 and report.failed == 0

        {:ok,
         %{
           "state" => if(passed, do: "passed", else: "failed"),
           "exit_code" => code,
           "check" => request["check"],
           "request_id" => request["request_id"],
           "commit" => request["commit"],
           "check_sha256" => check_sha(command),
           "reported" => reported(report),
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

  # The runner's reported shape: total, passed, failed, skipped, excluded, invalid.
  defp reported(report) do
    %{
      "total" => report.total,
      "passed" => report.passed,
      "failed" => report.failed,
      "skipped" => report.skipped,
      "excluded" => report.excluded,
      "invalid" => 0
    }
  end

  defp first(text, n) when byte_size(text) <= n, do: text
  defp first(text, n), do: binary_part(text, 0, n)

  defp last(text, n) when byte_size(text) <= n, do: ""
  defp last(text, n), do: binary_part(text, byte_size(text) - n, n)

  defp check_sha(command), do: Base.encode16(:crypto.hash(:sha256, command), case: :lower)

  defp destroy(dir), do: File.rm_rf!(dir)
end
