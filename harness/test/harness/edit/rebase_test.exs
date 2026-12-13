defmodule Harness.Edit.RebaseTest do
  @moduledoc """
  `Harness.Edit.Rebase`: when a stale `apply_edit` may be applied to the file
  as it stands. Pure table tests: every
  refusal the design names, and the chains it allows. The digests are real
  (`AshAgentTools.Kit.digest/1` of small texts), the records are what
  `Harness.Edit.PathLedger` holds.
  """

  use ExUnit.Case, async: true

  alias AshAgentTools.Kit
  alias Harness.Edit.Rebase

  @run "run-1"
  @step 7

  defp d(text), do: Kit.digest(text)
  defp call(id \\ "c-me", step \\ @step, run \\ @run), do: %{run: run, step: step, id: id}

  # An applied edit: the file went from `before` text to `after` text.
  defp applied(id, before, after_, selector, opts \\ []) do
    %{
      run: opts[:run] || @run,
      step: opts[:step] || @step,
      call: id,
      before: d(before),
      after: d(after_),
      selector: selector
    }
  end

  defp text_args(base, old, new, extra \\ %{}),
    do: Map.merge(%{"digest" => d(base), "old_text" => old, "new_text" => new}, extra)

  @v0 "one\ntwo\nthree\nfour\n"
  @v1 "ONE\ntwo\nthree\nfour\n"
  @v2 "ONE\nTWO\nthree\nfour\n"
  @v3 "ONE\nTWO\nTHREE\nfour\n"

  defp s1, do: applied("c-1", @v0, @v1, {:text, "one", "ONE"})
  defp s2, do: applied("c-2", @v1, @v2, {:text, "two", "TWO"})
  defp s3, do: applied("c-3", @v2, @v3, {:text, "three", "THREE"})

  describe "siblings of this turn: rebased" do
    test "one sibling is the only change" do
      assert {:rebase, %{digest: digest, over: ["c-1"]}} =
               Rebase.decide(:text, text_args(@v0, "four", "FOUR"), call(), @v1, [s1()])

      assert digest == d(@v1)
    end

    test "chains follow the siblings link by link, in the order they were applied" do
      assert {:rebase, %{digest: digest, over: ["c-1", "c-2", "c-3"]}} =
               Rebase.decide(:text, text_args(@v0, "four", "FOUR"), call(), @v3, [
                 s1(),
                 s2(),
                 s3()
               ])

      assert digest == d(@v3)
    end

    test "a call whose digest is a later link of the chain follows only the links after it" do
      assert {:rebase, %{over: ["c-2", "c-3"]}} =
               Rebase.decide(:text, text_args(@v1, "four", "FOUR"), call(), @v3, [
                 s1(),
                 s2(),
                 s3()
               ])
    end

    test "a sibling that was itself rebased chains on the digest it was applied to" do
      # c-1 applied to v0, c-2 was rebased and applied to v1: the ledger holds the real digests
      assert {:rebase, %{over: ["c-1", "c-2"]}} =
               Rebase.decide(:text, text_args(@v0, "three", "THREE"), call(), @v2, [s1(), s2()])
    end

    test "records before the first sibling (an older turn's edits) are ignored" do
      old = applied("c-old", "zero\n" <> @v0, @v0, {:text, "x", "y"}, step: 3)

      assert {:rebase, %{over: ["c-1"]}} =
               Rebase.decide(:text, text_args(@v0, "four", "FOUR"), call(), @v1, [old, s1()])
    end
  end

  describe "refused: the existing refusal stands" do
    test "unexplained staleness: no applied edit carries this digest" do
      args = text_args("some other text\n", "four", "FOUR")
      assert {:refuse, :unexplained} = Rebase.decide(:text, args, call(), @v1, [s1()])
      assert {:refuse, :unexplained} = Rebase.decide(:text, args, call(), @v1, [])
    end

    test "the digest is the digest AFTER a sibling, and something else moved the file on" do
      assert {:refuse, :unexplained} =
               Rebase.decide(:text, text_args(@v1, "four", "FOUR"), call(), "elsewhere\n", [s1()])
    end

    test "a sibling of an earlier turn is not a sibling: its result was in the model's context" do
      earlier = applied("c-1", @v0, @v1, {:text, "one", "ONE"}, step: @step - 4)

      assert {:refuse, :unexplained} =
               Rebase.decide(:text, text_args(@v0, "four", "FOUR"), call(), @v1, [earlier])
    end

    test "an edit of another run is not a sibling" do
      other = applied("c-1", @v0, @v1, {:text, "one", "ONE"}, run: "run-2")

      assert {:refuse, :unexplained} =
               Rebase.decide(:text, text_args(@v0, "four", "FOUR"), call(), @v1, [other])
    end

    test "a sibling that failed left no record: the file moved for another reason" do
      # c-1 failed (nothing written, nothing recorded); the file changed under the run
      assert {:refuse, :unexplained} =
               Rebase.decide(:text, text_args(@v0, "four", "FOUR"), call(), "formatted\n", [])
    end

    test "an external change after the last sibling" do
      external = "ONE\ntwo\nthree\nfour\n# formatted\n"

      assert {:refuse, :chain_broken} =
               Rebase.decide(:text, text_args(@v0, "four", "FOUR"), call(), external, [s1()])
    end

    test "an external change between two siblings breaks the link" do
      # c-1: v0 -> v1; a formatter: v1 -> f; c-3 applied to f
      f = "ONE\ntwo\nthree\nfour\n\n"
      after_f = "ONE\ntwo\nTHREE\nfour\n\n"
      c3 = applied("c-3", f, after_f, {:text, "three", "THREE"})

      assert {:refuse, :chain_broken} =
               Rebase.decide(:text, text_args(@v0, "four", "FOUR"), call(), after_f, [s1(), c3])
    end

    test "two siblings out of order: the records do not run from the digest to the file" do
      # newest first: the chain cannot be walked from c-1 to the current file
      assert {:refuse, :chain_broken} =
               Rebase.decide(:text, text_args(@v0, "four", "FOUR"), call(), @v2, [s2(), s1()])
    end

    test "a record of another step inside the chain breaks it" do
      later = applied("c-2", @v1, @v2, {:text, "two", "TWO"}, step: @step + 2)

      assert {:refuse, :chain_broken} =
               Rebase.decide(:text, text_args(@v0, "four", "FOUR"), call(), @v2, [s1(), later])
    end

    test "old_text that is no longer in the file" do
      assert {:refuse, :selector_not_found} =
               Rebase.decide(:text, text_args(@v0, "gone", "x"), call(), @v1, [s1()])

      # a sibling took the target away
      assert {:refuse, :selector_not_found} =
               Rebase.decide(:text, text_args(@v0, "one", "uno"), call(), @v1, [s1()])
    end

    test "old_text that occurs more than once" do
      v0 = "x = 1\ny = 2\nx = 1\n"
      v1 = "x = 1\ny = 20\nx = 1\n"
      sibling = applied("c-1", v0, v1, {:text, "y = 2", "y = 20"})

      assert {:refuse, :selector_ambiguous} =
               Rebase.decide(:text, text_args(v0, "x = 1", "x = 9"), call(), v1, [sibling])
    end

    test "replace_all is never rebased" do
      args = text_args(@v0, "four", "FOUR", %{"replace_all" => true})
      assert {:refuse, :replace_all} = Rebase.decide(:text, args, call(), @v1, [s1()])
    end

    test "an empty old_text resolves nothing" do
      assert {:refuse, :selector_not_found} =
               Rebase.decide(:text, text_args(@v0, "", "x"), call(), @v1, [s1()])
    end

    test "old_text that overlaps text a sibling replaced or wrote" do
      v0 = "alpha beta gamma\nzulu\n"
      v1 = "alpha BETA gamma\nzulu\n"
      sibling = applied("c-1", v0, v1, {:text, "beta", "BETA"})

      # the call's target contains what the sibling replaced
      assert {:refuse, :overlap} =
               Rebase.decide(:text, text_args(v0, "alpha BETA", "x"), call(), v1, [sibling])

      assert {:refuse, :overlap} =
               Rebase.decide(:text, text_args(v0, "BETA gamma", "x"), call(), v1, [sibling])

      # the call's target is inside what the sibling wrote
      big = applied("c-1", v0, v1, {:text, "alpha beta gamma", "alpha BETA gamma"})

      assert {:refuse, :overlap} =
               Rebase.decide(:text, text_args(v0, "BETA", "x"), call(), v1, [big])
    end

    test "a sibling's empty replacement (a deletion) is not an overlap with everything" do
      v0 = "keep\ndrop\nedit\n"
      v1 = "keep\nedit\n"
      deletion = applied("c-1", v0, v1, {:text, "drop\n", ""})

      assert {:rebase, %{over: ["c-1"]}} =
               Rebase.decide(:text, text_args(v0, "edit", "EDIT"), call(), v1, [deletion])
    end

    test "a call that does not say which turn made it" do
      assert {:refuse, :no_call} =
               Rebase.decide(:text, text_args(@v0, "four", "FOUR"), nil, @v1, [s1()])
    end

    test "a call without a digest has nothing to be stale against" do
      assert {:refuse, :no_digest} =
               Rebase.decide(:text, %{"old_text" => "four", "new_text" => "x"}, call(), @v1, [
                 s1()
               ])
    end
  end

  describe "structured selectors" do
    @src0 "defmodule M do\n  def a, do: 1\n  def b, do: 2\nend\n"
    @src1 "defmodule M do\n  def a, do: 10\n  def b, do: 2\nend\n"

    defp sym_args(symbol), do: %{"digest" => d(@src0), "symbol" => symbol, "new_source" => "x"}

    test "a different symbol of the same kind is rebased; whether it exists is the mechanism's call" do
      sibling = applied("c-1", @src0, @src1, {:symbol, "M.a/0"})

      assert {:rebase, %{over: ["c-1"], digest: digest}} =
               Rebase.decide(:symbol, sym_args("M.b/0"), call(), @src1, [sibling])

      assert digest == d(@src1)
    end

    test "the same symbol, or one inside the other, overlaps" do
      sibling = applied("c-1", @src0, @src1, {:symbol, "M.a/0"})

      assert {:refuse, :overlap} =
               Rebase.decide(:symbol, sym_args("M.a/0"), call(), @src1, [sibling])

      assert {:refuse, :overlap} = Rebase.decide(:symbol, sym_args("M"), call(), @src1, [sibling])

      assert {:refuse, :overlap} =
               Rebase.decide(:symbol, sym_args("M.a/0@doc"), call(), @src1, [sibling])
    end

    test "a text sibling and a symbol call are not provably independent" do
      sibling = applied("c-1", @src0, @src1, {:text, "def a, do: 1", "def a, do: 10"})

      assert {:refuse, :mixed_selectors} =
               Rebase.decide(:symbol, sym_args("M.b/0"), call(), @src1, [sibling])
    end

    test "a text call after a symbol sibling only needs its text to match once" do
      sibling = applied("c-1", @src0, @src1, {:symbol, "M.a/0"})
      args = text_args(@src0, "def b, do: 2", "def b, do: 20")

      assert {:rebase, %{over: ["c-1"]}} = Rebase.decide(:text, args, call(), @src1, [sibling])
    end

    test "headings are compared as paths, pointers likewise" do
      md0 = "# A\n\n## B\n\nb\n\n## C\n\nc\n"
      md1 = "# A\n\n## B\n\nbb\n\n## C\n\nc\n"
      sibling = applied("c-1", md0, md1, {:heading, "A > B"})
      args = %{"digest" => d(md0), "heading" => "A > C", "content" => "x"}

      assert {:rebase, %{over: ["c-1"]}} = Rebase.decide(:section, args, call(), md1, [sibling])

      assert {:refuse, :overlap} =
               Rebase.decide(:section, %{args | "heading" => "A"}, call(), md1, [sibling])

      j0 = ~s({"a": {"b": 1}, "c": 2}\n)
      j1 = ~s({"a": {"b": 5}, "c": 2}\n)
      sibling = applied("c-1", j0, j1, {:pointer, "/a/b"})

      jargs = fn ptr ->
        %{"digest" => d(j0), "operations" => [%{"op" => "set", "pointer" => ptr}]}
      end

      assert {:rebase, %{over: ["c-1"]}} =
               Rebase.decide(:json, jargs.("/c"), call(), j1, [sibling])

      assert {:refuse, :overlap} = Rebase.decide(:json, jargs.("/a"), call(), j1, [sibling])
    end
  end

  test "selector/2 names what each mechanism edited" do
    assert {:text, "o", "n"} = Rebase.selector(:text, %{"old_text" => "o", "new_text" => "n"})
    assert {:text, "o", ""} = Rebase.selector(:text, %{"old_text" => "o"})
    assert {:symbol, "M.a/0"} = Rebase.selector(:symbol, %{"symbol" => "M.a/0"})
    assert {:heading, "A > B"} = Rebase.selector(:section, %{"heading" => "A > B"})

    assert {:pointer, "/a"} =
             Rebase.selector(:json, %{"operations" => [%{"op" => "set", "pointer" => "/a"}]})
  end
end
