# SPDX-FileCopyrightText: 2026 Luke Galea
#
# SPDX-License-Identifier: MIT
defmodule Harness.Mission.ValidateCriteria do
  @moduledoc """
  Refuses a mission whose criteria would be misread by the done-condition:

    * an `"observe"` that is a map rather than a list (the package's staged
      check would otherwise treat the criterion as judged instead of refusing it);
    * a check named `"ticket-check"` outside a catalogue mission, where that
      name is reserved for the catalogue's hidden ticket check. A catalogue goal
      only counts when the criteria lock matches the catalogue item's.

  Runs on `define`, and on `revise` only when the criteria change, so a stored
  mission can still be revised, counted and retired.
  """
  use Ash.Resource.Change
  alias AshAcceptance.AgentRun.Criterion

  @impl true
  def change(changeset, _opts, _context) do
    action = changeset.action && changeset.action.name

    if action == :define or
         Ash.Changeset.changing_attribute?(changeset, :criteria) or
         Ash.Changeset.changing_attribute?(changeset, :goal_item) do
      validate(changeset)
    else
      changeset
    end
  end

  defp validate(changeset) do
    criteria = Ash.Changeset.get_attribute(changeset, :criteria)
    goal_item = Ash.Changeset.get_attribute(changeset, :goal_item)

    if is_list(criteria) do
      catalogue_ticket_check? = catalogue_ticket_check?(goal_item, criteria)

      duplicate_errors = duplicate_id_errors(criteria)

      validation_errors =
        criteria
        |> Enum.with_index()
        |> Enum.flat_map(&criterion_errors(&1, catalogue_ticket_check?))

      (duplicate_errors ++ validation_errors)
      |> Enum.reduce(changeset, fn message, cs ->
        Ash.Changeset.add_error(cs, field: :criteria, message: message)
      end)
    else
      changeset
    end
  end

  defp duplicate_id_errors(criteria) do
    criteria
    |> Enum.flat_map(fn
      criterion when is_map(criterion) ->
        case Criterion.normalize(criterion)["id"] do
          id when is_binary(id) and id != "" -> [id]
          _other -> []
        end

      _other ->
        []
    end)
    |> Enum.frequencies()
    |> Enum.filter(fn {_id, count} -> count > 1 end)
    |> Enum.map(fn {id, _count} -> "criteria contains a repeated id: #{id}" end)
  end

  defp catalogue_ticket_check?(goal_item, criteria) when is_binary(goal_item) do
    case Harness.Mission.Catalogue.item(goal_item) do
      {:ok, item} ->
        Enum.any?(item.checks || [], &(&1["id"] == "ticket-check")) and
          criteria_lock_matches?(criteria, item.criteria_lock)

      _ ->
        false
    end
  end

  defp catalogue_ticket_check?(_goal_item, _criteria), do: false

  defp criteria_lock_matches?(criteria, expected) do
    Harness.Mission.Catalogue.criteria_lock(criteria) == expected
  rescue
    _error -> false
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
