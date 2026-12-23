defmodule Fixture.OntologySource do
  @moduledoc """
  What the overlay (`docs/ontology.json`, `mix ash_ontology.overlay`) is generated from
  (`AshOntology.Source`): the question types (`Fixture.Types.question_types/0`), the
  semantic manifest of this app, and one backing kind no package declares, `landing`,
  for the types that hold landed source rows.

  The overlay is then the one description of the model the asker is built from
  (`Fixture.Ask.Overlay`): a type is offered to the asker when its entry's kind is not
  `landing`, and never because a list here names it.
  """
  @behaviour AshOntology.Source

  @landing "landing"

  @doc "The backing kind of a type that holds landed source rows."
  @spec landing_kind() :: String.t()
  def landing_kind, do: @landing

  @impl true
  def otp_app, do: :fixture

  @impl true
  def resources, do: Fixture.Types.question_types()

  @impl true
  def manifest, do: AshAgentTools.semantic_manifest(:fixture)

  @impl true
  def backing(resource) do
    if Fixture.Types.landing?(resource) do
      {:host, @landing,
       [
         %{
           kind: @landing,
           resource: inspect(resource),
           relation: AshOntology.Generator.relation_parts(resource)
         }
       ]}
    end
  end

  @impl true
  def packs_dir, do: nil

  @impl true
  def sections, do: %{}
end
