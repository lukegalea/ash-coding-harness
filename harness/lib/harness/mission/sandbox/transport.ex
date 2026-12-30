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

  @doc """
  Optional. The runner's check catalogue (`checks`): `{:ok, %{name => info}}`
  with each info `%{"check_sha256", "image", "image_source", "max_deadline_s"}`
  — `image_source` is `%{"repository", "commit"}` or `nil`, the commit the
  image's dependencies were built from — or `:unknown` when the runner does not
  answer the command (older runners refuse it). The adapter uses it, before
  uploading anything, to refuse a deadline over the check's maximum and a
  commit whose `mix.lock` differs from the image source commit's; `:unknown`
  means the check runs without that pre-check and the runner answers instead.
  """
  @callback checks() :: {:ok, %{String.t() => map()}} | :unknown
  @optional_callbacks checks: 0
end
