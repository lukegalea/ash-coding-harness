# SPDX-FileCopyrightText: 2026 Luke Galea
#
# SPDX-License-Identifier: MIT
defmodule Harness.Mission.Sandbox.Transport do
  @moduledoc """
  How `Harness.Mission.Sandbox` reaches a sandbox runner: one request in, one
  result out, written after the sandbox is gone. The request and result fields
  are the runner contract's (schema 2); anything beyond them is refused by the
  runner, not interpreted here.

  `evidence/0` is the class the check record carries: a real runner answers
  `"sandbox"`; a local stand-in answers with its own name, because running
  candidate code on the host is not sandbox evidence.
  """

  @doc """
  Submit `request` (`request_id`, `commit`, `source_sha256`, `bundle` path, `check`,
  `deadline_s`) and wait for the result. A second use of a `request_id` is refused by
  the runner, so a caller that lost its connection waits on the same id instead of
  starting twice. `{:ok, result}` with `state` one of `passed`, `failed`, `timed_out`,
  `resource_exceeded`, `cancelled`, `error`; a refusal is `{:error, {:kind, message}}`.
  """
  @callback submit(map()) :: {:ok, map()} | {:error, term()}

  @doc "The evidence class the transport's results carry."
  @callback evidence() :: String.t()
end
