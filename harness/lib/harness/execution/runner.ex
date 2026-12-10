defmodule Harness.Execution.Runner do
  @moduledoc """
  The harness's run-launch seam: start a run with project memory injected.

  Every harness run launcher (the mission engine, the benchmark runner, the
  facade) starts runs through `start/2` instead of calling the vendor
  `:start` create directly: it resolves the run subject's memory scope
  (`Harness.Memory.Retrieval.scope_for/2`), injects the retrieved
  `<project-memory>` section ahead of the run input, and then creates the
  run through the vendor `AshAgent.Run` `:start` action.

  Memory is best-effort context for the model — retrieval failure or an
  empty store leaves the input untouched and the run starts as it would
  without the memory layer.
  """
  alias Harness.Execution.{Identity, Run}
  alias Harness.Memory.Retrieval

  @doc """
  Start a run.

  `attrs` is the map/keyword for the vendor `:start` create (`:input`,
  `:run_key`, `:origin`, `:subject_type`, `:subject_id`, `:mode`, ... plus
  the `:agent` argument). Options: `:actor` (default the owner), `:k`
  (retrieval hits, default 5), `:scope` (override the subject-resolved
  scope).

  Returns the vendor create's `{:ok, run}` / `{:error, changeset}`.
  """
  def start(attrs, opts \\ []) do
    actor = Keyword.get(opts, :actor) || Identity.owner_actor()
    attrs = Map.new(attrs)

    input = Map.get(attrs, :input)

    attrs =
      if is_binary(input) and String.trim(input) != "" do
        scope =
          Keyword.get_lazy(opts, :scope, fn ->
            Retrieval.scope_for(Map.get(attrs, :subject_type), Map.get(attrs, :subject_id))
          end)

        Map.put(
          attrs,
          :input,
          Retrieval.injected_input(input, k: Keyword.get(opts, :k, 5), scope: scope)
        )
      else
        attrs
      end

    Ash.create(Run, attrs, action: :start, actor: actor)
  end
end
