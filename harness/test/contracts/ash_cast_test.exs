defmodule Harness.Contracts.AshCastTest do
  @moduledoc """
  What Ash's string cast does to a tool argument before any harness code sees it (docs/design/test-suite/contracts.md), pinned at the `ash` version below (`mix.lock`).

  `Ash.Type.String` turns `""` and whitespace-only input into `nil` and trims the rest unless the
  argument says `allow_empty?: true` / `trim?: false`. `new_text: ""` was the documented way to delete
  and reached the router as a missing field in 20 of 558 `apply_edit` calls, because every test built
  the router's input by hand, below the cast. This file pins the cast itself (the table, so a bump that
  changes a default is loud) and asserts what the tool actions' arguments do with it.

  Two findings of the first contract pass are pinned as KNOWN GAPS rather than fixed here (they change
  what a model may send, which belongs to the tool surface's owner): `kit_write`'s `content` is trimmed
  (a file written through the tool never ends in a newline) and cannot be empty. Each test says so in its
  name; when the tool surface changes them on purpose these tests are the ones to update.

  After a bump, read Ash's changelog, run `mix test --only contract`, then update `pins/0`.
  Pure: no database.
  """
  use ExUnit.Case, async: true

  @moduletag :contract

  @doc "The versions this file was written against (`Harness.Contracts.PinsTest` compares them with `mix.lock`)."
  def pins, do: [ash: "3.39.1"]

  # The cast an action argument goes through: cast_input, then the constraints.
  defp cast(value, constraints) do
    {:ok, constraints} = Ash.Type.init(Ash.Type.String, constraints)

    with {:ok, casted} <- Ash.Type.cast_input(Ash.Type.String, value, constraints) do
      Ash.Type.apply_constraints(Ash.Type.String, casted, constraints)
    end
  end

  describe "the string cast, cell by cell" do
    # value => result, per constraint set. `""` and `" "` are the empty cases; `"x \\n"` is a payload with
    # a trailing newline (every file the model writes ends in one).
    @table [
      {[], "", nil},
      {[], " ", nil},
      {[], "x \n", "x"},
      {[], "  x", "x"},
      {[allow_empty?: true], "", ""},
      {[allow_empty?: true], " ", ""},
      {[allow_empty?: true], "x \n", "x"},
      {[trim?: false], "", nil},
      {[trim?: false], " ", nil},
      {[trim?: false], "x \n", "x \n"},
      {[trim?: false, allow_empty?: true], "", ""},
      {[trim?: false, allow_empty?: true], " ", " "},
      {[trim?: false, allow_empty?: true], "x \n", "x \n"}
    ]

    for {constraints, value, expected} <- @table do
      test "#{inspect(constraints)} casts #{inspect(value)} to #{inspect(expected)}" do
        assert {:ok, unquote(expected)} == cast(unquote(value), unquote(constraints))
      end
    end

    test "nil stays nil whatever the constraints say (a missing argument is not an empty one)" do
      assert {:ok, nil} == cast(nil, allow_empty?: true)
      assert {:ok, nil} == cast(nil, [])
    end
  end

  describe "the tool actions' arguments" do
    defp arguments(action, args),
      do: Ash.ActionInput.for_action(Harness.ToolCall, action, Map.new(args))

    test "apply_edit's new_text survives empty and whitespace-only, so a deletion reaches the router" do
      assert %{new_text: ""} =
               arguments(:kit_apply_edit, path: "a.ex", old_text: "dead()", new_text: "").arguments

      assert %{new_text: ""} =
               arguments(:kit_apply_edit, path: "a.ex", old_text: "dead()", new_text: " \n").arguments
    end

    test "apply_edit's new_text is the only declared way to send the empty string" do
      empty_ok =
        for action <- Ash.Resource.Info.actions(Harness.ToolCall),
            action.type == :action,
            argument <- action.arguments,
            argument.type in [Ash.Type.String, :string],
            argument.constraints[:allow_empty?] == true,
            do: {action.name, argument.name}

      assert empty_ok == [{:kit_apply_edit, :new_text}],
             "the tool arguments that may be \"\": #{inspect(empty_ok)}. A new one is fine, but name it here: " <>
               "every other string argument turns \"\" into nil ."
    end

    test "KNOWN GAP: kit_write trims its content, so a written file never keeps a trailing newline" do
      input = arguments(:kit_write, path: "a.ex", content: "  def x, do: 1\n")
      assert input.arguments.content == "def x, do: 1"
    end

    test "KNOWN GAP: kit_write cannot write an empty file, the cast makes content nil and it is required" do
      refute arguments(:kit_write, path: ".keep", content: "").valid?
    end
  end
end
