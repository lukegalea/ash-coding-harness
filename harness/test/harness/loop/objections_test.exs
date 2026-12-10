defmodule Harness.Loop.ObjectionsTest do
  use ExUnit.Case, async: true

  alias Harness.Loop.{ObjectionDecision, Objections}

  @resource_source """
  defmodule Harness.Note do
    use Ash.Resource, data_layer: :postgres

    def attributes do
      [
        id: {:uuid, [primary?: true, readonly: true]},
        title: :string
      ]
    end

    def actions do
      [
        create: :default,
        read: :default
      ]
    end
  end
  """

  @plain_source """
  defmodule Harness.Note do
    def hello, do: "world"
  end
  """

  describe "ash_tool? / ASH_TOOL_RE" do
    test "matches card names and mcp-prefixed names" do
      assert Objections.ash_tool?("ash_describe")
      assert Objections.ash_tool?("ash_edit")
      assert Objections.ash_tool?("mcp__harness_ash_validate")
      assert Objections.ash_tool?("ash_process_instance")
      refute Objections.ash_tool?("grep")
      refute Objections.ash_tool?("ashless")
      refute Objections.ash_tool?("bash")
      # the unanchored substring match is the workbench semantics: a name
      # merely CONTAINING a card name matches (prefix-robust by design)
      assert Objections.ash_tool?("mash_edit")
    end

    test "usage helpers over recent tool lists" do
      assert Objections.has_ash_tool_usage?(["read", "ash_search"])
      refute Objections.has_ash_tool_usage?(["read", "grep"])

      assert Objections.has_symbol_tool_usage?(["lsp_definition"])
      assert Objections.has_symbol_tool_usage?(["serena_find_symbol"])
      assert Objections.has_symbol_tool_usage?(["ash_describe"])
      refute Objections.has_symbol_tool_usage?(["grep"])
    end

    test "never throws on non-binary / non-list input" do
      refute Objections.ash_tool?(nil)
      refute Objections.ash_tool?(42)
      refute Objections.has_ash_tool_usage?(nil)
      refute Objections.has_ash_tool_usage?(42)
      refute Objections.has_symbol_tool_usage?(nil)
    end
  end

  describe "path predicates" do
    test "elixir_path? gates on the extension" do
      assert Objections.elixir_path?("lib/harness/note.ex")
      assert Objections.elixir_path?("lib/mix.exs")
      refute Objections.elixir_path?("README.md")
      refute Objections.elixir_path?("lib/note")
      refute Objections.elixir_path?(nil)
    end

    test "test_path? marks the test tree" do
      assert Objections.test_path?("test/harness/note_test.exs")
      assert Objections.test_path?("test")
      refute Objections.test_path?("lib/test_helper.ex")
      refute Objections.test_path?(nil)
    end
  end

  describe "classify_file/2" do
    test "Ash DSL source classifies :dsl with the markers it declares" do
      assert {:dsl, markers} = Objections.classify_file("lib/harness/note.ex", @resource_source)
      assert "use Ash.Resource" in markers
      assert "attributes do" in markers
      assert "def attributes" in markers
      assert "actions do" in markers
    end

    test "block-form def markers classify :dsl individually" do
      cases = [
        {"def relationships do", "def relationships"},
        {"defp policy", "defp policy"},
        {"def calc do", "def calc"},
        {"def aggregate do", "def aggregate"},
        {"def code_interface do", "def code_interface"},
        {"use Ash.Domain", "use Ash.Domain"}
      ]

      for {snippet, expected_marker} <- cases do
        source = "defmodule X do\n  #{snippet}\n  end\nend"
        assert {:dsl, markers} = Objections.classify_file("lib/x.ex", source)
        assert expected_marker in markers
      end
    end

    test "plain Elixir source classifies :non_dsl" do
      assert {:non_dsl, []} = Objections.classify_file("lib/harness/note.ex", @plain_source)
    end

    test "non-Elixir paths never classify, even with marker-shaped prose" do
      assert {:non_dsl, []} = Objections.classify_file("README.md", "use Ash.Resource actions do")
    end

    test "non-binary source classifies :non_dsl and never throws" do
      assert {:non_dsl, []} = Objections.classify_file("lib/x.ex", nil)
      assert {:non_dsl, []} = Objections.classify_file(nil, nil)
    end
  end

  describe "check_fast_file/2" do
    test "a file with no Ash DSL markers at all is clean" do
      assert %ObjectionDecision{action: :allow, kind: :elixir, markers: [], low_risk: false} =
               Objections.check_fast_file("lib/harness/note.ex", @plain_source)
    end

    test "a DSL file raises an :nudge objection pointing at the Ash tools" do
      assert %ObjectionDecision{action: :nudge, kind: :ash, additional_context: ctx, reason: nil} =
               Objections.check_fast_file("lib/harness/note.ex", @resource_source)

      assert ctx =~ "lib/harness/note.ex"
      assert ctx =~ "ash_describe"
      assert ctx =~ "ash_edit"

      assert "use Ash.Resource" in Objections.check_fast_file(
               "lib/harness/note.ex",
               @resource_source
             ).markers
    end

    test "non-Elixir paths are :allow with kind nil" do
      assert %ObjectionDecision{action: :allow, kind: nil, markers: []} =
               Objections.check_fast_file("README.md", "use Ash.Resource actions do")
    end

    test "test-tree files are flagged low_risk, markers stay factual" do
      decision = Objections.check_fast_file("test/harness/note_test.exs", @resource_source)
      assert decision.low_risk
      assert {:dsl, _} = Objections.classify_file("test/harness/note_test.exs", @resource_source)
      assert %ObjectionDecision{action: :nudge, kind: :ash} = decision
    end

    test "never throws on nil input" do
      assert %ObjectionDecision{action: :allow, kind: nil} = Objections.check_fast_file(nil, nil)
    end
  end

  describe "dsl_search_nudge/2" do
    test "a search tool aimed at a DSL marker gets the nudge" do
      ctx = Objections.dsl_search_nudge("grep", %{pattern: "actions do"})
      assert is_binary(ctx)
      assert ctx =~ "ash_search"

      assert Objections.dsl_search_nudge("grep", %{"query" => ["use Ash.Resource"]})

      assert Objections.dsl_search_nudge("read", %{
               path: "lib/x.ex",
               grep_keywords: ["defp policy"]
             })

      assert Objections.search_tool?("find")
      assert Objections.search_tool?("glob")
    end

    test "no marker in the args, or a non-search tool: no nudge" do
      refute Objections.dsl_search_nudge("grep", %{pattern: "defmodule"})
      refute Objections.dsl_search_nudge("bash", %{pattern: "actions do"})
      refute Objections.dsl_search_nudge("grep", %{})
      refute Objections.dsl_search_nudge("grep", nil)
      refute Objections.dsl_search_nudge(nil, %{pattern: "actions do"})
    end
  end
end
