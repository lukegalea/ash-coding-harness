defmodule Harness.Contracts.AshCastTest do
  @moduledoc """
  What Ash's string cast does to a tool argument before any harness code sees it (docs/design/test-suite/contracts.md), pinned at the `ash` version below (`mix.lock`).

  `Ash.Type.String` turns `""` and whitespace-only input into `nil` and trims the rest unless the
  argument says `allow_empty?: true` / `trim?: false`. `new_text: ""` was the documented way to delete
  and reached the router as a missing field in 20 of 558 `apply_edit` calls, because every test built
  the router's input by hand, below the cast. This file pins the cast itself (the table, so a bump that
  changes a default is loud) and asserts what the tool actions' arguments do with it.

  The tool surface answers the cast for the text that lands in a file: `kit_write`'s `content`, the
  replacement and the matched snippet of an edit, the source of a symbol or a section. Those arguments say
  `trim?: false` (and, where the empty string is a value, `allow_empty?: true`): the bytes the model sends
  are the bytes the tool gets, so a file written through the tool keeps its trailing newline and first-line
  indent and can be empty, and a deletion through `new_text: ""` is not a missing argument. Identifiers
  (paths, names, selectors) keep the default trim. `the tool actions' arguments` below says which is which;
  a text argument added to a tool must be named in it.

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

    defp string_arguments do
      for action <- Ash.Resource.Info.actions(Harness.ToolCall),
          action.type == :action,
          argument <- action.arguments,
          argument.type in [Ash.Type.String, :string],
          do: {action.name, argument}
    end

    test "apply_edit's new_text survives empty and whitespace-only exactly, so a deletion reaches the router" do
      assert %{new_text: ""} =
               arguments(:kit_apply_edit, path: "a.ex", old_text: "dead()", new_text: "").arguments

      assert %{new_text: " \n"} =
               arguments(:kit_apply_edit, path: "a.ex", old_text: "dead()", new_text: " \n").arguments
    end

    test "the string arguments that may be \"\" are the replacement of an edit and the content of a file, and only those" do
      empty_ok =
        for {action, argument} <- string_arguments(),
            argument.constraints[:allow_empty?] == true,
            do: {action, argument.name}

      assert Enum.sort(empty_ok) ==
               [{:kit_apply_edit, :new_text}, {:kit_edit, :new_text}, {:kit_write, :content}],
             "the tool arguments that may be \"\": #{inspect(empty_ok)}. A new one is fine, but name it here: " <>
               "every other string argument turns \"\" into nil ."
    end

    test "the string arguments that keep their bytes are the text that lands in a file, and only those" do
      exact =
        for {action, argument} <- string_arguments(),
            argument.constraints[:trim?] == false,
            do: {action, argument.name}

      assert Enum.sort(exact) ==
               Enum.sort([
                 {:kit_write, :content},
                 {:kit_edit, :old_text},
                 {:kit_edit, :new_text},
                 {:kit_apply_edit, :old_text},
                 {:kit_apply_edit, :new_text},
                 {:kit_apply_edit, :new_source},
                 {:kit_apply_edit, :content},
                 {:kit_edit_symbol, :new_source},
                 {:kit_edit_section, :content},
                 {:ash_edit, :body}
               ]),
             "the tool arguments that are not trimmed: #{inspect(exact)}. Text that lands in a file must be here " <>
               "(trim?: false), and an identifier (a path, a name, a selector) must not."
    end

    test "kit_write keeps its content's trailing newline" do
      input = arguments(:kit_write, path: "a.ex", content: "def x, do: 1\n")
      assert input.valid?
      assert input.arguments.content == "def x, do: 1\n"
    end

    test "kit_write keeps its content's leading whitespace and its blank lines" do
      content = "  def x, do: 1\n\n\n    # indented\n"
      assert arguments(:kit_write, path: "a.ex", content: content).arguments.content == content
    end

    test "kit_write accepts the empty string: an empty file can be written" do
      input = arguments(:kit_write, path: ".keep", content: "")
      assert input.valid?
      assert input.arguments.content == ""
    end

    test "kit_write keeps whitespace-only content as it is" do
      for content <- [" ", "\n", "\n\n", "\t \n", "   \n  "] do
        input = arguments(:kit_write, path: "a.txt", content: content)
        assert input.valid?, "#{inspect(content)} was refused"
        assert input.arguments.content == content
      end
    end

    test "kit_write still requires its content: a missing or null one is not an empty file" do
      refute arguments(:kit_write, path: "a.ex").valid?
      refute arguments(:kit_write, path: "a.ex", content: nil).valid?
    end

    test "kit_edit's new_text may be empty (a deletion) and keeps its bytes; its old_text keeps its too" do
      input = arguments(:kit_edit, path: "a.ex", old_text: "  dead()\n", new_text: "")
      assert input.valid?
      assert %{old_text: "  dead()\n", new_text: ""} = input.arguments

      input = arguments(:kit_edit, path: "a.ex", old_text: "x", new_text: "  y\n")
      assert input.arguments.new_text == "  y\n"
    end

    test "kit_edit still requires its new_text: a missing one is not a deletion" do
      refute arguments(:kit_edit, path: "a.ex", old_text: "x").valid?
    end

    test "the sources of a symbol or a section keep their indentation and newlines" do
      source = "  def x do\n    1\n  end\n"

      assert arguments(:kit_edit_symbol, path: "a.ex", symbol: "A.x/0", new_source: source).arguments.new_source ==
               source

      assert arguments(:kit_edit_section, path: "a.md", heading: "Setup", content: "    code\n").arguments.content ==
               "    code\n"
    end

    test "an identifier is still trimmed: a path, a symbol, a selector, a digest" do
      args =
        arguments(:kit_apply_edit,
          path: " a.ex\n",
          symbol: "  A.x/0 ",
          heading: " Setup ",
          digest: "sha256:abc\n",
          new_source: "x"
        ).arguments

      assert %{path: "a.ex", symbol: "A.x/0", heading: "Setup", digest: "sha256:abc"} = args
      assert arguments(:kit_write, path: " a.ex\n", content: "x").arguments.path == "a.ex"
    end
  end
end
