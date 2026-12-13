defmodule Harness.Loop.EditPolicyTest do
  @moduledoc """
  The dynamic structured-edit note's detection, on synthetic
  conversations: which most-recent turn earns a note, which earns none, and
  the never-twice-in-a-row rule. Pure — no model calls.
  """
  use ExUnit.Case, async: true

  alias Harness.Loop.EditPolicy

  defp call(id, name, args),
    do: %{id: id, function: %{name: name, arguments: Jason.encode!(args)}}

  defp assistant(calls), do: %{role: :assistant, content: [], tool_calls: calls}
  defp result(id, text), do: %{role: :tool, tool_call_id: id, content: [%{text: text}]}

  # One tool turn per step: an assistant message with one call, then its result.
  defp history(steps) do
    steps
    |> Enum.with_index()
    |> Enum.flat_map(fn {{name, args}, i} ->
      [assistant([call("c#{i}", name, args)]), result("c#{i}", ~s({"ok":true}))]
    end)
  end

  @big %{"path" => "lib/harness/note.ex", "old_text" => "def a do\n  1\n  2\n  3\nend"}
  @one_line %{"path" => "lib/harness/note.ex", "old_text" => "x = 1", "new_text" => "x = 2"}

  test "a multi-line .ex edit earns the edit_symbol note, naming the file and the line count" do
    msgs = [%{role: :user, content: "go"}] ++ history([{"edit", @big}])

    note = EditPolicy.note(msgs)
    assert note =~ "edit on lib/harness/note.ex rewrote 5 lines"
    assert note =~ "edit_symbol"
    assert note =~ "function-level"
  end

  test "a .exs file earns the note too" do
    msgs = history([{"edit", %{@big | "path" => "test/helper.exs"}}])
    assert EditPolicy.note(msgs) =~ "edit on test/helper.exs rewrote 5 lines"
  end

  test "a one-line edit earns nothing" do
    refute EditPolicy.note(history([{"edit", @one_line}]))
  end

  test "a three-line edit is a tweak, not function-level: nothing" do
    three = %{"path" => "lib/a.ex", "old_text" => "a\nb\nc", "new_text" => "a\nb\nd"}
    refute EditPolicy.note(history([{"edit", three}]))
  end

  test "a large .md edit earns the edit_section note" do
    md = %{"path" => "docs/setup.md", "old_text" => "## Postgres\n\none\ntwo\nthree\nfour"}
    note = EditPolicy.note(history([{"edit", md}]))
    assert note =~ "edit on docs/setup.md rewrote 6 lines"
    assert note =~ "edit_section"
    refute note =~ "edit_symbol"
  end

  test "other extensions earn nothing" do
    big = %{"path" => "config/app.json", "old_text" => "a\nb\nc\nd\ne", "new_text" => "z"}
    refute EditPolicy.note(history([{"edit", big}]))

    noext = %{"path" => "Makefile", "old_text" => "a\nb\nc\nd\ne", "new_text" => "z"}
    refute EditPolicy.note(history([{"edit", noext}]))
  end

  test "only the plain edit triggers: edit_symbol, edit_section, write and reads do not" do
    for name <- ~w(edit_symbol edit_section write read) do
      args =
        case name do
          "edit_section" -> %{"path" => "d.md", "heading" => "h", "content" => "a\nb\nc\nd\ne"}
          "write" -> %{"path" => "lib/a.ex", "content" => "a\nb\nc\nd\ne"}
          _ -> %{"path" => "lib/a.ex", "symbol" => "A.f/0", "new_source" => "a\nb\nc\nd\ne"}
        end

      refute EditPolicy.note(history([{name, args}])),
             "expected no note for a #{name} call"
    end
  end

  test "the most recent tool turn decides: a big edit followed by a read earns nothing" do
    msgs =
      history([
        {"edit", @big},
        {"read", %{"path" => "lib/harness/note.ex"}}
      ])

    refute EditPolicy.note(msgs)
  end

  test "never twice in a row for the same file" do
    msgs = history([{"edit", @big}, {"edit", @big}])
    refute EditPolicy.note(msgs)

    # A different file after the first earns its own note.
    other = %{@big | "path" => "lib/harness/other.ex"}
    assert EditPolicy.note(history([{"edit", @big}, {"edit", other}])) =~ "other.ex"

    # And the rule is per file: back to the first file after another file's
    # edit fires again.
    assert EditPolicy.note(history([{"edit", @big}, {"edit", other}, {"edit", @big}])) =~
             "lib/harness/note.ex"
  end

  test "several calls in one turn: the first qualifying edit wins" do
    msgs = [
      %{
        role: :assistant,
        content: [],
        tool_calls: [call("m1", "edit", @big), call("m2", "grep", %{"pattern" => "x"})]
      },
      result("m1", ~s({"ok":true})),
      result("m2", ~s({"ok":true}))
    ]

    assert EditPolicy.note(msgs) =~ "lib/harness/note.ex"
  end

  test "the string-keyed call shape (arguments as a JSON string) is read like the atom shape" do
    msgs = [
      %{
        role: :assistant,
        content: [],
        tool_calls: [
          %{
            "id" => "s1",
            "function" => %{"name" => "prefix__edit", "arguments" => Jason.encode!(@big)}
          }
        ]
      },
      %{role: :tool, tool_call_id: "s1", content: "ok"}
    ]

    assert EditPolicy.note(msgs) =~ "edit_symbol"
  end

  test "the Ash action-input wrapper is unwrapped: arguments under an \"input\" key" do
    # The shape a live run journals: the package serializes the tool call with
    # the action's input nested (an early smoke run never fired a note
    # because the policy read the wrapper, not the input).
    wrapped = %{"input" => Map.new(@big, fn {k, v} -> {k, v} end)}

    msgs = history([{"edit", wrapped}])
    note = EditPolicy.note(msgs)
    assert note =~ "edit on lib/harness/note.ex rewrote 5 lines"
    assert note =~ "edit_symbol"
  end

  test "junk shapes are total: junk input, no tool calls, empty conversation" do
    assert EditPolicy.note(:junk) == nil
    assert EditPolicy.note([]) == nil
    assert EditPolicy.note([%{role: :user, content: "go"}]) == nil
    assert EditPolicy.note([%{role: :assistant, content: "thinking", tool_calls: nil}]) == nil
  end
end
