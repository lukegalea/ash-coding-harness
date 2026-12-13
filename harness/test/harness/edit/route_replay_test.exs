defmodule Harness.Edit.RouteReplayTest do
  @moduledoc """
  The real failing `apply_edit` calls of the 12-10..12 journals (the 50 route-level rejections of 558 calls) replayed through the router.

  `test/fixtures/apply_edit_replay.json` holds each call's arguments as the
  router sees them after the action's cast (strings trimmed, an empty
  `new_text` kept, nils dropped; file contents capped at 140 chars — the
  router never reads them) and the outcome the contract calls for:

    * the model asked to delete (`new_text` empty) — it must route, not be
      rejected (the cast used to turn "" into nil);
    * the model sent the replacement under another field name with an
      unambiguous selector — it routes and records the reading;
    * a selector is missing — a teaching error naming that selector;
    * the replacement is missing — a teaching error naming `new_text`.

  Pure: no workspace, no model.
  """

  use ExUnit.Case, async: true

  alias Harness.Edit.Route

  @fixture Path.join([__DIR__, "..", "..", "fixtures", "apply_edit_replay.json"])
  @external_resource @fixture
  @cases @fixture |> File.read!() |> Jason.decode!()

  test "the fixture is the 50 replayed route-level rejections" do
    assert length(@cases) == 50
  end

  for %{"id" => id, "args" => args, "expect" => expect} <- @cases do
    @case_args args
    @case_expect expect

    test "replay #{id}" do
      result = Route.pick(@case_args)

      case @case_expect do
        %{"routes" => "text", "normalized" => normalized} ->
          assert {:ok, :text, "edit", tool_args, ^normalized} = result
          assert is_binary(tool_args["new_text"])
          assert tool_args["old_text"] == @case_args["old_text"]

        %{"routes" => "symbol", "normalized" => normalized} ->
          assert {:ok, :symbol, "edit_symbol", tool_args, ^normalized} = result
          assert tool_args["symbol"] == @case_args["symbol"]

        %{"error" => needle} ->
          assert {:error, message} = result
          assert message =~ needle
      end
    end
  end
end
