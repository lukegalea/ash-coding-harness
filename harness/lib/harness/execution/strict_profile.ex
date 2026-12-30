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
  3. **A cleaned environment for child processes.** A strict shell child runs under
     `env -i` with exactly the variables this module composes: the harness session's
     environment (keys, tokens, whatever the operator exported) does not reach code
     the run executes.

  The refusal messages teach the way back, the way every gate in this harness does.
  """

  @clean_defaults [
    {"PATH", "PATH"},
    {"HOME", "HOME"},
    {"TMPDIR", "TMPDIR"},
    {"LANG", "C.UTF-8"},
    {"TERM", "dumb"}
  ]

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

  def verb_refusal(_verb), do: nil

  @doc """
  The command words a strict run executes, cleaned: `env -i` with exactly the composed
  variables, then the command's own leading NAME=value words folded in. The harness
  session's environment — keys, tokens, operator exports — does not reach the child.
  """
  @spec clean_words(String.t(), [{String.t(), String.t()}]) :: String.t()
  def clean_words(command, command_env \\ []) do
    # One pass resolves values, one quotes: tuples stay tuples until the quoting.
    vars =
      for {name, source} <- @clean_defaults do
        {name, (source && System.get_env(source)) || default_for(name)}
      end
      |> Kernel.++(command_env)
      |> Enum.map(fn {name, value} ->
        AshAgentTools.Kit.shq(name) <> "=" <> AshAgentTools.Kit.shq(value)
      end)
      |> Enum.join(" ")

    "env -i " <> vars <> " " <> command
  end

  defp default_for("TMPDIR"), do: "/tmp"
  defp default_for("HOME"), do: System.user_home!()
  defp default_for(_), do: ""
end
