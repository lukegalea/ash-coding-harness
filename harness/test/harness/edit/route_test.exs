defmodule Harness.Edit.RouteTest do
  @moduledoc """
  The intent-level edit router: the exactly-one-selector
  contract, the mechanism each selector routes to, the underlying kit tool
  and argument map it produces, and error messages that teach the contract.
  Pure — no model calls, no workspace.
  """

  use ExUnit.Case, async: true

  alias Harness.Edit.Route

  test "old_text + new_text routes to the text mechanism" do
    assert {:ok, :text, "edit", args, []} =
             Route.pick(%{
               "path" => "harness/lib/harness/note.ex",
               "digest" => "d1",
               "old_text" => "a = 1",
               "new_text" => "a = 2"
             })

    assert args == %{
             "path" => "harness/lib/harness/note.ex",
             "digest" => "d1",
             "old_text" => "a = 1",
             "new_text" => "a = 2"
           }
  end

  test "replace_all rides along with the text mechanism" do
    assert {:ok, :text, "edit", args, []} =
             Route.pick(%{
               "path" => "a.md",
               "old_text" => "x",
               "new_text" => "",
               "replace_all" => true
             })

    assert args["replace_all"] == true
    assert args["new_text"] == ""
  end

  test "symbol routes to the symbol mechanism with its own arguments" do
    assert {:ok, :symbol, "edit_symbol", args, []} =
             Route.pick(%{
               "path" => "harness/lib/harness/note.ex",
               "symbol" => "Harness.Note.priority/0",
               "new_source" => "def priority, do: :high",
               "mode" => "replace",
               "digest" => "d1"
             })

    assert args["symbol"] == "Harness.Note.priority/0"
    assert args["new_source"] == "def priority, do: :high"
    assert args["mode"] == "replace"
    assert args["digest"] == "d1"
  end

  test "heading routes to the section mechanism" do
    assert {:ok, :section, "edit_section", args, []} =
             Route.pick(%{
               "path" => "docs/setup.md",
               "heading" => "Setup > Postgres",
               "content" => "line"
             })

    assert args["heading"] == "Setup > Postgres"
    assert args["content"] == "line"
  end

  test "pointer routes to the json mechanism as one set operation, decoding the value" do
    assert {:ok, :json, "edit_json", args, []} =
             Route.pick(%{
               "path" => "config/app.json",
               "pointer" => "/retries",
               "value" => "3",
               "digest" => "d1"
             })

    assert args["operations"] == [%{"op" => "set", "pointer" => "/retries", "value" => 3}]
    assert args["digest"] == "d1"
  end

  test "pointer set keeps objects and unparsed strings" do
    assert {:ok, :json, "edit_json", %{"operations" => [%{"value" => value}]}, []} =
             Route.pick(%{"path" => "a.json", "pointer" => "/a", "value" => ~s({"x": [1, true]})})

    assert value == %{"x" => [1, true]}

    assert {:ok, :json, "edit_json", %{"operations" => [%{"value" => "not json {"}]}, []} =
             Route.pick(%{"path" => "a.json", "pointer" => "/a", "value" => "not json {"})
  end

  test "pointer delete omits the value" do
    assert {:ok, :json, "edit_json",
            %{"operations" => [%{"op" => "delete", "pointer" => "/a/0"}]}, []} =
             Route.pick(%{"path" => "a.json", "pointer" => "/a/0", "mode" => "delete"})
  end

  test "pointer set without a value is a contract error" do
    assert {:error, message} = Route.pick(%{"path" => "a.json", "pointer" => "/a"})
    assert message =~ "needs value"
  end

  test "an unknown pointer mode is a contract error" do
    assert {:error, message} =
             Route.pick(%{
               "path" => "a.json",
               "pointer" => "/a",
               "value" => "1",
               "mode" => "prepend"
             })

    assert message =~ "mode"
  end

  test "no selector teaches the contract" do
    assert {:error, message} = Route.pick(%{"path" => "a.ex", "digest" => "d1"})
    assert message =~ "exactly one selector"
    assert message =~ "symbol"
    assert message =~ "heading"
    assert message =~ "pointer"
    assert message =~ "old_text"
  end

  test "two selectors are rejected, naming both" do
    assert {:error, message} =
             Route.pick(%{
               "path" => "a.ex",
               "symbol" => "A.a/0",
               "old_text" => "x",
               "new_text" => "y"
             })

    assert message =~ "exactly one selector"
    assert message =~ "symbol, old_text"
  end

  test "an empty string selector is not given" do
    assert {:ok, :text, "edit", _args, []} =
             Route.pick(%{"path" => "a.ex", "symbol" => "", "old_text" => "x", "new_text" => "y"})
  end

  test "old_text without new_text names the missing field and echoes the call's shape" do
    assert {:error, message} =
             Route.pick(%{
               "path" => "a.ex",
               "digest" => "sha256:" <> String.duplicate("a", 64),
               "old_text" => "x\ny"
             })

    assert message =~ "old_text without new_text"
    assert message =~ ~s(the empty string "" to delete)
    # the shape, never the contents
    assert message =~ "path=a.ex"
    assert message =~ "old_text=(2 line(s), 3 bytes)"
    refute message =~ "x\ny"
  end

  describe "explicit empty new_text" do
    test "is a deletion, not a missing field" do
      assert {:ok, :text, "edit", %{"old_text" => "dead()", "new_text" => ""}, []} =
               Route.pick(%{"path" => "a.ex", "old_text" => "dead()", "new_text" => ""})
    end
  end

  describe "a replacement under another name, selector unambiguous" do
    test "old_text with new_source is read as new_text and says so" do
      assert {:ok, :text, "edit", %{"new_text" => "y", "old_text" => "x"} = args, normalized} =
               Route.pick(%{"path" => "a.ex", "old_text" => "x", "new_source" => "y"})

      assert normalized == ["new_source read as new_text"]
      refute Map.has_key?(args, "new_source")
    end

    test "old_text with content is read as new_text" do
      assert {:ok, :text, "edit", %{"new_text" => "y"}, ["content read as new_text"]} =
               Route.pick(%{"path" => "a.ex", "old_text" => "x", "content" => "y"})
    end

    test "two candidate replacements are not guessed between" do
      assert {:error, message} =
               Route.pick(%{
                 "path" => "a.ex",
                 "old_text" => "x",
                 "new_source" => "y",
                 "content" => "z"
               })

      assert message =~ "old_text without new_text"
    end

    test "a real new_text is never overridden by a stray companion" do
      assert {:ok, :text, "edit", %{"new_text" => "y"}, []} =
               Route.pick(%{
                 "path" => "a.ex",
                 "old_text" => "x",
                 "new_text" => "y",
                 "new_source" => "z"
               })
    end

    test "symbol with new_text is read as new_source" do
      assert {:ok, :symbol, "edit_symbol", %{"new_source" => "def a, do: 2"}, normalized} =
               Route.pick(%{"path" => "a.ex", "symbol" => "A.a/0", "new_text" => "def a, do: 2"})

      assert normalized == ["new_text read as new_source"]
    end

    test "symbol delete with a stray new_text is not rewritten" do
      assert {:ok, :symbol, "edit_symbol", args, []} =
               Route.pick(%{
                 "path" => "a.ex",
                 "symbol" => "A.a/0",
                 "mode" => "delete",
                 "new_text" => "x"
               })

      refute Map.has_key?(args, "new_source")
    end

    test "new_source stays the symbol's replacement when new_text rides along" do
      assert {:ok, :symbol, "edit_symbol", %{"new_source" => "s"}, []} =
               Route.pick(%{
                 "path" => "a.ex",
                 "symbol" => "A.a/0",
                 "new_source" => "s",
                 "new_text" => "t"
               })
    end
  end

  describe "a companion field without its selector names the missing selector" do
    for {field, selector} <- [
          {"new_source", "symbol"},
          {"content", "heading"},
          {"value", "pointer"},
          {"new_text", "old_text"}
        ] do
      @field field
      @selector selector

      test "#{field} without #{selector}" do
        assert {:error, message} = Route.pick(%{"path" => "a.ex", @field => "payload text"})
        assert message =~ "#{@field} is the"
        assert message =~ "#{@selector} is missing"
        assert message =~ "path=a.ex"
        assert message =~ "#{@field}=(1 line(s), 12 bytes)"
        refute message =~ "payload text"
      end
    end
  end

  describe "stale_message/2" do
    @current "def a, do: 1\n\ndef b, do: 2\n"

    test "an old_text that still occurs once is located, with the fresh digest" do
      message = Route.stale_message(%{"old_text" => "def b, do: 2"}, @current)
      assert message =~ AshAgentTools.Kit.digest(@current)
      assert message =~ "nothing was written"
      assert message =~ "line 3"
      assert message =~ "no read is needed"
    end

    test "an old_text that no longer matches says to read" do
      message = Route.stale_message(%{"old_text" => "def c, do: 3"}, @current)
      assert message =~ AshAgentTools.Kit.digest(@current)
      assert message =~ "no longer matches"
      refute message =~ "no read is needed"
    end

    test "an old_text that now repeats says to read" do
      message = Route.stale_message(%{"old_text" => "def"}, "def a\ndef b\n")
      assert message =~ "occurs 2 times"
      refute message =~ "no read is needed"
    end

    test "replace_all and non-text selectors get the digest without a locator promise" do
      for args <- [%{"old_text" => "def", "replace_all" => true}, %{"symbol" => "A.a/0"}] do
        message = Route.stale_message(args, @current)
        assert message =~ AshAgentTools.Kit.digest(@current)
        refute message =~ "no read is needed"
        assert message =~ "otherwise read the file"
      end
    end
  end

  describe "not_found_message/2" do
    test "a DSL section names its entities and the whole-section fallback" do
      message =
        Route.not_found_message("Harness.Note/actions", [
          "Harness.Note",
          "Harness.Note/actions/record",
          "Harness.Note/actions/read"
        ])

      assert message =~ "is a section"
      assert message =~ "Harness.Note/actions/record, Harness.Note/actions/read"
      refute message =~ "Closest"
      assert message =~ "old_text + new_text"
    end

    test "a plain miss lists the closest name paths" do
      message = Route.not_found_message("Harness.Note.nope/0", ["Harness.Note.priority/0"])
      assert message =~ "not a symbol in this file"
      assert message =~ "Closest: Harness.Note.priority/0"
    end
  end
end
