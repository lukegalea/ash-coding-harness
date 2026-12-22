defmodule Fixture.Asker do
  @moduledoc """
  The asker's read path in this VM: the tools an agent run would offer it, and the lint
  that says which types it cannot read.

  The toolset is the primary read of every question type, landing types included, built
  by `AshAgent.Run.Toolset.build/3` for the asker's actor. Which of them are offered is
  decided by the actor's grants and the effects declarations, not by this module: a
  landing type is not offered because the asker holds no grant on it.

  `AshAgent.Run.Toolset.build/3` drops a target it cannot resolve (an action with no
  effects declaration) and a read the actor may not run, with no error. `lint/2` turns
  that silence into a finding: every type the asker should read must have an offered
  in-loop read, and a type without one is named with the reason.

  This module names no type of the model: the types come from `Fixture.Types`.
  """

  alias AshAgent.Invocation.Target
  alias AshAgent.Run.Toolset

  @typedoc "Why a type has no offered read."
  @type reason ::
          :no_read_action | :no_effects_declaration | :not_in_loop | :not_permitted | :not_offered

  @doc """
  The agent version the asker runs under: one toolset entry, the primary read, for each
  of `types`.
  """
  @spec version([module()]) :: %{toolset: [map()]}
  def version(types \\ Fixture.Types.question_types()) do
    %{
      toolset:
        for type <- types, action = Ash.Resource.Info.primary_action(type, :read), action do
          %{"target" => Target.name(type, action.name)}
        end
    }
  end

  @doc "The toolset `actor` is offered in `tenant` for the reads of `types`."
  @spec toolset(term(), term(), [module()]) :: Toolset.t()
  def toolset(actor, tenant, types \\ Fixture.Types.question_types()),
    do: Toolset.build(version(types), actor, tenant)

  @doc "The context a tool callback runs under, as the loop hands it."
  @spec context(term(), term()) :: map()
  def context(actor, tenant), do: %{actor: actor, tenant: tenant, context: %{}}

  @doc """
  Checks that every one of `expected` has an offered in-loop read in `toolset`, and
  that no type outside `expected` has one.

  Returns `:ok`, or `{:error, findings}` where each finding is
  `{:missing, type, reason}` or `{:unexpected, type}`. A type is never assumed
  readable: it passes only when an offered tool's target resolves to it.
  """
  @spec lint([module()], Toolset.t(), term(), term()) ::
          :ok | {:error, [{:missing, module(), reason()} | {:unexpected, module()}]}
  def lint(expected, %Toolset{} = toolset, actor, tenant) do
    offered =
      for {_name, %{in_loop?: true, resolved: %{resource: resource}}} <- toolset.by_name,
          into: MapSet.new(),
          do: resource

    missing =
      for type <- expected, not MapSet.member?(offered, type) do
        {:missing, type, reason(type, actor, tenant)}
      end

    unexpected =
      for type <- Enum.sort_by(offered, &inspect/1), type not in expected, do: {:unexpected, type}

    case missing ++ unexpected do
      [] -> :ok
      findings -> {:error, findings}
    end
  end

  # Why `type` has no offered read: the first thing on the path from its primary read
  # to an offered tool that fails.
  defp reason(type, actor, tenant) do
    with %{} = action <- Ash.Resource.Info.primary_action(type, :read) || :no_read_action,
         {:ok, target} <- resolve(type, action),
         true <- Toolset.in_loop?(target) || :not_in_loop,
         true <-
           Ash.can?({type, action.name}, actor, tenant: tenant, maybe_is: true) ||
             :not_permitted do
      :not_offered
    else
      reason when is_atom(reason) -> reason
    end
  end

  defp resolve(type, action) do
    case Target.resolve(Target.name(type, action.name)) do
      {:ok, target} -> {:ok, target}
      {:error, _message} -> :no_effects_declaration
    end
  end
end
