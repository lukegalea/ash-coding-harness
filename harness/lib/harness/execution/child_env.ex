# SPDX-FileCopyrightText: 2026 Luke Galea
#
# SPDX-License-Identifier: MIT
defmodule Harness.Execution.ChildEnv do
  @moduledoc """
  One environment for every child process that runs repository or agent code:
  the done-condition's checks (and the landing gate that re-runs them), a task's
  setup and its test command, journeys, workspace commands, and the agent's own
  tools (`run`, `shell`, `test`, `diagnostics`, edits).

  Every profile passes no credentials: no `HARNESS_*` variable (the harness's
  own configuration and keys), and nothing whose name ends in `KEY`, `TOKEN`,
  `SECRET` or `PASSWORD` (`OPENROUTER_API_KEY`, `PLANE_API_TOKEN`, `PGPASSWORD`,
  ...) unless the task declared it (`Harness.Drive.Task` `env:`).

  Under the strict profile (`Harness.Execution.StrictProfile`, ONT-230) the
  child gets exactly the clean list — `PATH`, `HOME`, `TMPDIR`, `LANG=C.UTF-8`
  and `TERM=dumb` — plus the names the task declared.

  A task names the variables a check really needs (a test database password,
  say) in its `env:` front matter, so they are part of the approved criterion.
  The harness's own variables cannot be declared; a refused name is reported by
  name, never by value.

  The result is the `:env` option for `System.cmd/3` (and `AshAgentTools.Kit.sh/4`):
  every parent variable not wanted is listed with `nil` (unset), and each wanted
  variable with its value.
  """

  alias Harness.Execution.StrictProfile

  @credential_suffixes ~w(KEY TOKEN SECRET PASSWORD)
  @harness_prefix "HARNESS_"

  @doc """
  The `:env` option for a child that runs repository or agent code.

  Options:
    * `:allowed` — variable names a task declared (they arrive even when
      credential-shaped, in both profiles)
    * `:extra` — `{name, value}` pairs the caller composes (a verb's `MIX_ENV`,
      ...), overriding anything of the same name
    * `:env` — the parent environment to read (default `System.get_env()`), for
      tests
  """
  @spec for_child(keyword()) :: [{String.t(), String.t() | nil}]
  def for_child(opts \\ []) do
    parent = Keyword.get(opts, :env) || System.get_env()
    allowed = opts |> Keyword.get(:allowed, []) |> List.wrap() |> Enum.filter(&is_binary/1)
    allowed_set = MapSet.new(allowed)
    extra = Keyword.get(opts, :extra, [])

    entries =
      if StrictProfile.enabled?() do
        strict(parent, allowed)
      else
        default(parent, allowed_set)
      end

    override(entries, extra)
  end

  @doc "Whether `name` is one of the harness's own variables (never passed, never declarable)."
  @spec harness_name?(String.t()) :: boolean()
  def harness_name?(name), do: String.starts_with?(name, @harness_prefix)

  @doc "Whether `name` names a credential (`*KEY`, `*TOKEN`, `*SECRET`, `*PASSWORD`)."
  @spec credential?(String.t()) :: boolean()
  def credential?(name) do
    up = String.upcase(name)
    Enum.any?(@credential_suffixes, &String.ends_with?(up, &1))
  end

  @doc """
  The clean list (ONT-230) and the task's declared names as `{name, value}` pairs,
  for a strict child; `parent` is the environment read from.
  """
  @spec strict_vars(map(), [String.t()]) :: [{String.t(), String.t()}]
  def strict_vars(parent \\ System.get_env(), allowed \\ []) do
    clean = [
      {"PATH", parent["PATH"] || ""},
      {"HOME", parent["HOME"] || System.user_home!()},
      {"TMPDIR", parent["TMPDIR"] || "/tmp"},
      {"LANG", "C.UTF-8"},
      {"TERM", "dumb"}
    ]

    declared =
      for name <- allowed, is_binary(parent[name]), do: {name, parent[name]}

    Enum.uniq_by(clean ++ declared, &elem(&1, 0))
  end

  defp strict(parent, allowed) do
    clean = strict_vars(parent, allowed)
    keep = MapSet.new(clean, &elem(&1, 0))
    removals = for {name, _} <- parent, not MapSet.member?(keep, name), do: {name, nil}
    removals ++ clean
  end

  defp default(parent, allowed_set) do
    removals =
      for {name, _} <- parent,
          not MapSet.member?(allowed_set, name),
          harness_name?(name) or credential?(name),
          do: {name, nil}

    declared =
      for name <- MapSet.to_list(allowed_set), is_binary(parent[name]), do: {name, parent[name]}

    removals ++ declared
  end

  defp override(entries, []), do: entries

  defp override(entries, extra) do
    extra_names = MapSet.new(extra, &elem(&1, 0))
    Enum.reject(entries, fn {name, _} -> MapSet.member?(extra_names, name) end) ++ extra
  end
end
