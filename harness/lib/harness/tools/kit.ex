defmodule Harness.Tools.Kit do
  @moduledoc """
  The coding kit (engine slice 3.1 served on a mission workspace:
  `read`, `grep`, `glob`, `edit`, `write`, `shell`, `test` and
  `diagnostics`, plus the structured edits (slice 3.3:
  `edit_symbol`, `edit_section`, `edit_json` and `rewrite`. Tool-level
  parity with omp's read/edit/write/bash/grep/glob, plus a parsed test
  report and a touched-files compile baseline.

  The implementations are `AshAgentTools.Kit` (pure functions over an
  explicit root) and, for the structured edits, `Harness.Edit` (this
  repository's modules: symbol spans, Markdown heading trees, JSON
  pointers, `ExAST` codemods, and the format/compile gate behind them).
  This module maps a tool call's arguments onto them with the workspace's
  settings: the Mix project lives in `harness/`, and `test` is
  `Harness.Tools.Local.run_tests/2` (the `TestReport` parse).
  The governed declarations (effects, the model-facing tool schema) are on
  `Harness.ToolCall`.
  """

  alias AshAgentTools.Kit
  alias Harness.Edit
  alias Harness.Tools.Local
  alias Harness.Tools.ShellGuard

  @project "harness"

  @tools ~w(read grep glob edit write shell test diagnostics edit_symbol edit_section edit_json rewrite)

  @doc "The kit's tool names."
  def tools, do: @tools

  @doc "Runs kit tool `tool` with `args` (string keys) on the workspace at `root`."
  @spec execute(String.t(), String.t(), map()) :: {:ok, map()} | {:error, term()}
  def execute(root, "read", args),
    do:
      Kit.Read.read(root, arg(args, "path"),
        offset: arg(args, "offset"),
        limit: arg(args, "limit")
      )

  def execute(root, "grep", args) do
    Kit.Grep.grep(root, arg(args, "pattern"),
      path: arg(args, "path"),
      glob: arg(args, "glob"),
      ignore_case: arg(args, "ignore_case") == true,
      fixed: arg(args, "fixed") == true,
      offset: arg(args, "offset"),
      limit: arg(args, "limit")
    )
  end

  def execute(root, "glob", args),
    do: Kit.Glob.glob(root, arg(args, "pattern"), limit: arg(args, "limit"))

  def execute(root, "edit", args) do
    Kit.Edit.edit(root, arg(args, "path"), arg(args, "old_text"), arg(args, "new_text") || "",
      expected_digest: arg(args, "digest"),
      replace_all: arg(args, "replace_all") == true
    )
  end

  def execute(root, "write", args),
    do:
      Kit.Edit.write(root, arg(args, "path"), arg(args, "content") || "",
        expected_digest: arg(args, "digest")
      )

  # The kit's shell takes absolute paths and `..` (the file tools do not): confine it first.
  def execute(root, "shell", args) do
    command = arg(args, "command")

    with :ok <- ShellGuard.check(root, command) do
      Kit.Shell.run(root, command, timeout: arg(args, "timeout"))
    end
  end

  def execute(root, "test", args), do: Local.run_tests(root, args)

  def execute(root, "diagnostics", _args), do: Kit.Diagnostics.run(root, project: @project)

  # Structured edits (engine 3.3.
  def execute(root, "edit_symbol", args) do
    Edit.Symbol.edit(root, arg(args, "path"), arg(args, "symbol"), arg(args, "new_source"),
      mode: arg(args, "mode"),
      expected_digest: arg(args, "digest")
    )
  end

  def execute(root, "edit_section", args) do
    Edit.Markdown.edit_section(
      root,
      arg(args, "path"),
      arg(args, "heading"),
      arg(args, "content"),
      mode: arg(args, "mode"),
      expected_digest: arg(args, "digest")
    )
  end

  def execute(root, "edit_json", args) do
    Edit.Json.edit(root, arg(args, "path"), arg(args, "operations"),
      schema: arg(args, "schema"),
      expected_digest: arg(args, "digest")
    )
  end

  def execute(root, "rewrite", args) do
    opts =
      [
        paths: arg(args, "paths") || ["#{@project}/lib/**/*.ex", "#{@project}/test/**/*.exs"],
        dry_run: arg(args, "apply") != true,
        inside: arg(args, "inside"),
        not_inside: arg(args, "not_inside")
      ]
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)

    Edit.Rewrite.rewrite(root, arg(args, "pattern"), arg(args, "replacement"), opts)
  end

  def execute(_root, tool, _args), do: {:error, {:unknown_tool, tool}}

  # `Harness.ToolCall.Actions` stringifies argument keys before dispatch.
  defp arg(args, key), do: Map.get(args, key)
end
