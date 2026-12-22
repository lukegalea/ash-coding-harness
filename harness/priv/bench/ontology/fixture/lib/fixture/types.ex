defmodule Fixture.Types do
  @moduledoc """
  Which types a question may be about, and which of them hold landed rows.

  Read from configuration (`:question_domains`, `:landing_domains`), never from a list
  of resource names, so the code that provisions grants and builds the asker's toolset
  names no type of the model it serves.
  """

  @doc "Every type of the question domains, landing types included, sorted by name."
  @spec question_types() :: [module()]
  def question_types do
    :fixture
    |> Application.fetch_env!(:question_domains)
    |> Enum.flat_map(&Ash.Domain.Info.resources/1)
    |> Enum.sort_by(&inspect/1)
  end

  @doc "Whether `resource` holds landed source rows."
  @spec landing?(module()) :: boolean()
  def landing?(resource) do
    Ash.Resource.Info.domain(resource) in Application.fetch_env!(:fixture, :landing_domains)
  end

  @doc "The types the asker may read: every question type that is not a landing type."
  @spec asker_types() :: [module()]
  def asker_types, do: Enum.reject(question_types(), &landing?/1)

  @doc "The landing types."
  @spec landing_types() :: [module()]
  def landing_types, do: Enum.filter(question_types(), &landing?/1)
end
