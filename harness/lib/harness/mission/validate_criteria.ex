# SPDX-FileCopyrightText: 2026 Luke Galea
#
# SPDX-License-Identifier: MIT
defmodule Harness.Mission.ValidateCriteria do
  @moduledoc """
  Refuses a mission whose criteria would be misread by the done-condition:

    * an `"observe"` that is a map rather than a list (the package's staged
      check would otherwise treat the criterion as judged instead of refusing it);
    * a check named `"ticket-check"` outside a catalogue mission, where that
      name is reserved for the catalogue's hidden ticket check.
  """
  use Ash.Resource.Change
  alias AshAcceptance.AgentRun.Criterion

  @impl true
  def change(changeset, _opts, _context) do
    criteria = Ash.Changeset.get_attribute(changeset, :criteria)
    goal_item = Ash.Changeset.get_attribute(changeset, :goal_item)

    if is_list(criteria) do
      catalogue_ticket_check? =
        case Harness.Mission.Catalogue.item(goal_item) do
          {:ok, item} -> Enum.any?(item.checks || [], &(&1["id"] == "ticket-check"))
          _ -> false
        end

      criteria
      |> Enum.with_index()
      |> Enum.flat_map(&criterion_errors(&1, catalogue_ticket_check?))
      |> Enum.reduce(changeset, fn message, cs ->
        Ash.Changeset.add_error(cs, field: :criteria, message: message)
      end)
    else
      changeset
    end
  end

  defp criterion_errors({criterion, index}, catalogue_ticket_check?) when is_map(criterion) do
    c = Criterion.normalize(criterion)
    label = "criteria[#{index}]" <> if(is_binary(c["id"]), do: " (#{c["id"]})", else: "")

    observe_errors =
      if is_map(c["observe"]) do
        ["#{label}: observe must be a list of observations, got a map"]
      else
        []
      end

    reserved_errors =
      if is_list(c["observe"]) and not catalogue_ticket_check? do
        for o <- c["observe"],
            is_map(o),
            o["check"] == "ticket-check" do
          "#{label}: check id ticket-check is reserved for catalogue missions"
        end
      else
        []
      end

    observe_errors ++ reserved_errors
  end

  defp criterion_errors(_other, _catalogue_ticket_check?), do: []
end
