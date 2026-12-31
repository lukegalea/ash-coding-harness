# SPDX-FileCopyrightText: 2026 Luke Galea
#
# SPDX-License-Identifier: MIT
defmodule Harness.Execution.StrictProfile do
  @moduledoc """
  The strict tool lane (ONT-230): what a run may execute when the profile is strict.

  Off by default. `HARNESS_STRICT_PROFILE=1` in the harness's environment (or the app
  env `:harness, :strict_profile`) turns it on, which is what a bench arm sets for a
  paired draw — the flag is the arm's single variable.

  Strict means three things, per the round's protocol:

  1. **No free-form shell.** The `shell` tool is refused at dispatch; a run reaches the
     shell only through the command catalog's named verbs (`run` with `verb`), which
     declare what they run and compose the invocation themselves.
  2. **Per-command admission.** Catalog verbs that evaluate arbitrary code are refused
     — `mix.eval` today; the list is data here so the round can extend it without
     touching the dispatch.
  3. **A cleaned environment for child processes.** `Harness.Execution.ChildEnv`
     composes one environment for every child that runs repository or agent code;
     under strict a child gets exactly the clean list — `PATH`, `HOME`, `TMPDIR`,
     `LANG=C.UTF-8`, `TERM=dumb` — plus the names a task declared, so the harness
     session's environment does not reach code the run executes. In both profiles
     credentials are kept out of every child.

  The refusal messages teach the way back, the way every gate in this harness does.
  """

  # Catalog verbs that run code the task wrote or chose: arbitrary evaluation, the
  # hole per-command admission exists to close.
  @refused_verbs ~w(mix.eval)

  @doc "Whether the strict lane is on."
  @spec enabled?() :: boolean()
  def enabled?, do: Application.get_env(:harness, :strict_profile, false)

  @doc "Turn the lane on or off in-process (tests, a bench arm that toggles per draw)."
  @spec set(boolean()) :: :ok
  def set(enabled), do: Application.put_env(:harness, :strict_profile, enabled)

  @doc "`true` when strict refuses kit tool `tool` outright."
  @spec refused_tool?(String.t()) :: boolean()
  def refused_tool?("shell"), do: enabled?()
  def refused_tool?(_tool), do: false

  @doc "`true` when strict refuses catalog `verb`."
  @spec refused_verb?(String.t()) :: boolean()
  def refused_verb?(verb), do: enabled?() and verb in @refused_verbs

  @doc """
  The refusal for kit tool `tool` under strict, or `nil` when it runs. The message
  names the way back — the catalog verbs — the way every gate here does.
  """
  @spec refusal(String.t()) :: String.t() | nil
  def refusal("shell") do
    if enabled?() do
      "the strict profile runs catalog verbs only: call `run` with a declared verb " <>
        "(mix compile, mix test, git status, and the rest of the command catalog), or " <>
        "`test` for the task's own check"
    end
  end

  def refusal(_tool), do: nil

  @doc "The refusal for catalog `verb` under strict, or `nil` when it composes."
  @spec verb_refusal(String.t()) :: String.t() | nil
  def verb_refusal(verb) do
    if enabled?() and verb in @refused_verbs do
      "the strict profile refuses #{verb}: it evaluates arbitrary code; use the catalog's " <>
        "declared verbs (mix compile, mix test and the rest)"
    end
  end
end
