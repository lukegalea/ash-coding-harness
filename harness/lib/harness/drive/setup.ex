defmodule Harness.Drive.Setup do
  @moduledoc """
  A task's `setup:` command (`Harness.Drive.Task`): run once in the task's checkout before its run
  starts, outside the agent's tools, under the task's own timeout. Its output is not kept; a
  failure is reported with the tail of it.

  The command runs with the one child environment (`Harness.Execution.ChildEnv`):
  no credentials in any profile, and the clean list under strict. The task's
  declared `env:` names (`opts[:env]`) arrive in both profiles.
  """

  alias Harness.Execution.ChildEnv
  alias Harness.Mission.Checks

  @tail_bytes 2_000

  @doc """
  Run `command` in `dir` for at most `timeout` seconds. `:ok` or `{:error, reason}`.
  `opts[:env]` lists the variable names the task declared (`Harness.Drive.Task`).
  """
  @spec run(String.t(), String.t(), pos_integer(), keyword()) :: :ok | {:error, String.t()}
  def run(dir, command, timeout, opts \\ []) when is_integer(timeout) and timeout > 0 do
    allowed = Keyword.get(opts, :env, [])

    # `System.cmd` only (AGENTS.md): the cwd rides on `sh -c`, the limit on `timeout`.
    full =
      "cd #{quote_shell(dir)} && timeout -k 10 #{timeout} sh -c #{quote_shell(command)} 2>&1"

    case System.cmd("/bin/sh", ["-c", full],
           env: ChildEnv.for_child(allowed: allowed, closed_view: false),
           stderr_to_stdout: true
         ) do
      {_out, 0} ->
        :ok

      {_out, code} when code in [124, 137] ->
        {:error, "setup ran out of its timeout (#{timeout} s): #{command}"}

      {out, code} ->
        {:error, "setup exited #{code}: #{command}\n" <> tail(out)}
    end
  rescue
    e -> {:error, "setup could not run: " <> Exception.message(e)}
  end

  defp tail(out) do
    out = Checks.scrub(out)
    size = byte_size(out)

    if size <= @tail_bytes,
      do: out,
      else: String.replace_invalid(binary_part(out, size - @tail_bytes, @tail_bytes))
  end

  defp quote_shell(s), do: "'" <> String.replace(s, "'", "'\\''") <> "'"
end
