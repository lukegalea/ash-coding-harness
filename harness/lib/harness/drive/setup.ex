defmodule Harness.Drive.Setup do
  @moduledoc """
  A task's `setup:` command (`Harness.Drive.Task`): run once in the task's checkout before its run
  starts, outside the agent's tools, under the task's own timeout. Its output is not kept; a
  failure is reported with the tail of it.

  The command's environment drops the bench driver's variables, as a check's does
  (`Harness.Mission.Checks.child_env/1`).
  """

  alias Harness.Mission.Checks

  @tail_bytes 2_000

  @doc "Run `command` in `dir` for at most `timeout` seconds. `:ok` or `{:error, reason}`."
  @spec run(String.t(), String.t(), pos_integer()) :: :ok | {:error, String.t()}
  def run(dir, command, timeout) when is_integer(timeout) and timeout > 0 do
    # `System.cmd` only (AGENTS.md): the cwd rides on `sh -c`, the limit on `timeout`.
    full =
      "cd #{quote_shell(dir)} && timeout -k 10 #{timeout} sh -c #{quote_shell(command)} 2>&1"

    case System.cmd("/bin/sh", ["-c", full], env: Checks.child_env(), stderr_to_stdout: true) do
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
