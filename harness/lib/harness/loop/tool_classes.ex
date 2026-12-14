defmodule Harness.Loop.ToolClasses do
  @moduledoc """
  Which of the host's model-facing tools change the workspace, read from the tool declarations.

  The loop guards (`AshAgent.Loop.Guards`: `loop_repeat`, `no_progress_reading`, `rerun_failing`) reset
  their counts at the last successful EDIT-class call, so a tool that edits but is not named to them
  makes every count run through its edits. `@loop_tools` in `Harness.AgentRuntime` was a hand-kept
  list that named `ash_edit` only: `apply_edit` and the structured edits (`edit_symbol`,
  `edit_section`, `edit_json`, `rewrite`) were never in it, and all 24 reproducible `rerun_failing`
  kills in a study of recorded runs (the private line's journals; not repeatable from this repository)
  sat on a successful `apply_edit` between the counted reruns.

  The class is now a fact about each tool's declaration on `Harness.ToolCall`: the tool's action carries an
  `AshAgent.Effects` declaration, and a `kind` of `:edit`, `:delete` or `:move` is a tool that mutates
  workspace files. `edit_tools/0` is the model-facing names of those tools (the `tools` block's names, not the
  actions'), so a tool added with an edit-class declaration joins every consumer without a second list to
  forget. `:execute` tools (`shell`, `run`, `test`, `diagnostics`) are not edits by declaration: the guards
  must keep seeing `test` as a test, and a shell command's effect is not known from the call.
  """

  @mutating_kinds [:edit, :delete, :move]

  @doc "The effect kinds that make a tool edit-class."
  @spec mutating_kinds() :: [atom()]
  def mutating_kinds, do: @mutating_kinds

  @doc """
  Every model-facing tool of `Harness.ToolCall` with its action and effects declaration:
  `[{tool_name, action_name, %AshAgent.Effects.Effect{} | nil}]`, in declaration order.
  """
  @spec declared() :: [{String.t(), atom(), struct() | nil}]
  def declared do
    for %{name: name, action: action} <- AshAi.Info.tools(Harness.ToolCall) do
      {Atom.to_string(name), action, AshAgent.Effects.Info.effect(Harness.ToolCall, action)}
    end
  end

  @doc "The names of the tools whose declaration is a workspace mutation (`mutating_kinds/0`)."
  @spec edit_tools() :: [String.t()]
  def edit_tools do
    for {name, _action, %{kind: kind}} <- declared(), kind in @mutating_kinds, do: name
  end
end
