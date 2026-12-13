defmodule Harness.Tools.KitDigestChainTest do
  @moduledoc """
  Sibling edits of one file through the kit: the tool calls of one model turn run concurrently, each carrying the
  digest of the one read the model had. Concurrent edits of a path run one at
  a time (no lost update); a stale call that is a sibling of edits this run
  applied in the same turn and nothing else is applied to the file as it now
  stands, and says what it followed; every other stale call is refused as it
  always was. Real workspaces, real concurrency, no model.
  """

  use ExUnit.Case, async: true

  alias AshAgentTools.Kit
  alias Harness.Execution.Executor.InVm

  @run "5a1c6f00-0000-4000-8000-000000000001"
  @note "harness/lib/note.txt"
  @src "harness/lib/m.ex"

  @note_text Enum.map_join(~w(a b c d e f), "", &"#{&1} = 1\n")

  setup do
    root = Harness.TestTmp.dir("kit_chain")
    File.mkdir_p!(Path.join(root, "harness/lib"))
    File.write!(Path.join(root, @note), @note_text)

    File.write!(
      Path.join(root, @src),
      "defmodule M do\n  def a, do: 1\n  def b, do: 2\nend\n"
    )

    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, root: root, digest: Kit.digest(@note_text)}
  end

  defp key(step, id), do: "run:#{@run}:#{step}:#{id}"

  defp edit(root, digest, {old, new}, step, id, extra \\ %{}) do
    args =
      Map.merge(
        %{
          "path" => @note,
          "digest" => digest,
          "old_text" => old,
          "new_text" => new,
          "__call" => key(step, id)
        },
        extra
      )

    InVm.execute(root, "apply_edit", args)
  end

  defp symbol(root, digest, symbol, source, step, id) do
    InVm.execute(root, "apply_edit", %{
      "path" => @src,
      "digest" => digest,
      "symbol" => symbol,
      "new_source" => source,
      "__call" => key(step, id)
    })
  end

  defp read(root, path \\ @note), do: File.read!(Path.join(root, path))

  describe "sibling edits of one turn" do
    test "six concurrent edits from one digest all land, none is lost", %{
      root: root,
      digest: digest
    } do
      results =
        ~w(a b c d e f)
        |> Task.async_stream(
          fn x -> edit(root, digest, {"#{x} = 1", "#{x} = 2"}, 4, "call-#{x}") end,
          max_concurrency: 6,
          ordered: false,
          timeout: 30_000
        )
        |> Enum.map(fn {:ok, result} -> result end)

      assert Enum.all?(results, &match?({:ok, %{mechanism: "text"}}, &1)), inspect(results)
      assert read(root) == Enum.map_join(~w(a b c d e f), "", &"#{&1} = 2\n")

      # exactly one call met its own digest; the k-th to be applied followed the k-1 before it
      followed = for {:ok, p} <- results, do: length(Map.get(p, :rebased_over, []))
      assert Enum.sort(followed) == [0, 1, 2, 3, 4, 5]

      for {:ok, %{rebased_over: over, digest_before: before}} <- results do
        assert Enum.all?(over, &String.starts_with?(&1, "call-"))
        assert String.starts_with?(before, "sha256:")
      end
    end

    test "the rebased result is a plain edit result: the digest after is the file's", %{
      root: root,
      digest: digest
    } do
      assert {:ok, %{digest: d1} = first} = edit(root, digest, {"a = 1", "a = 2"}, 4, "c1")
      refute Map.has_key?(first, :rebased_over)

      assert {:ok, %{digest: d2, rebased_over: ["c1"], digest_before: ^d1, mechanism: "text"}} =
               edit(root, digest, {"b = 1", "b = 2"}, 4, "c2")

      assert d2 == Kit.digest(read(root))
      assert read(root) =~ "a = 2\nb = 2\n"
    end

    test "a digest-less edit is a sibling too: the ledger takes the file's own digest", %{
      root: root,
      digest: digest
    } do
      assert {:ok, _} = edit(root, nil, {"a = 1", "a = 2"}, 4, "c1")

      assert {:ok, %{rebased_over: ["c1"]}} = edit(root, digest, {"b = 1", "b = 2"}, 4, "c2")
    end

    test "a sibling that failed is not followed: nothing was written and nothing recorded", %{
      root: root,
      digest: digest
    } do
      assert {:error, _} = edit(root, digest, {"zzz = 9", "zzz = 10"}, 4, "c1-bad")
      assert {:ok, first} = edit(root, digest, {"a = 1", "a = 2"}, 4, "c2")
      refute Map.has_key?(first, :rebased_over)

      assert {:ok, %{rebased_over: ["c2"]}} = edit(root, digest, {"b = 1", "b = 2"}, 4, "c3")
    end

    test "different symbols of one file land too", %{root: root} do
      digest = Kit.digest(read(root, @src))

      results =
        [{"M.a/0", "  def a, do: 10"}, {"M.b/0", "  def b, do: 20"}]
        |> Enum.with_index()
        |> Task.async_stream(
          fn {{sym, source}, i} -> symbol(root, digest, sym, source, 4, "s#{i}") end,
          max_concurrency: 2,
          ordered: false,
          timeout: 30_000
        )
        |> Enum.map(fn {:ok, r} -> r end)

      assert [{:ok, %{mechanism: "symbol"}}, {:ok, %{mechanism: "symbol"}}] = results
      assert read(root, @src) =~ "def a, do: 10"
      assert read(root, @src) =~ "def b, do: 20"
      assert Enum.count(results, &match?({:ok, %{rebased_over: [_]}}, &1)) == 1
    end
  end

  describe "refused: the stale refusal stands, nothing is written" do
    test "a call of the NEXT turn: its context already held the new digest", %{
      root: root,
      digest: digest
    } do
      assert {:ok, %{digest: fresh}} = edit(root, digest, {"a = 1", "a = 2"}, 4, "c1")
      before = read(root)

      assert {:error, {:stale_file, message}} = edit(root, digest, {"b = 1", "b = 2"}, 9, "c2")
      assert read(root) == before
      assert message =~ fresh
      assert message =~ "no read is needed"

      # and the retry the refusal invites, with the fresh digest, lands
      assert {:ok, %{digest: _}} = edit(root, fresh, {"b = 1", "b = 2"}, 9, "c2-retry")
    end

    test "a call that does not say which turn made it", %{root: root, digest: digest} do
      assert {:ok, _} = edit(root, digest, {"a = 1", "a = 2"}, 4, "c1")

      assert {:error, {:stale_file, _}} =
               InVm.execute(root, "apply_edit", %{
                 "path" => @note,
                 "digest" => digest,
                 "old_text" => "b = 1",
                 "new_text" => "b = 2"
               })
    end

    test "a call of another run", %{root: root, digest: digest} do
      assert {:ok, _} = edit(root, digest, {"a = 1", "a = 2"}, 4, "c1")

      other = "run:5a1c6f00-0000-4000-8000-0000000000ff:4:c2"

      assert {:error, {:stale_file, _}} =
               InVm.execute(root, "apply_edit", %{
                 "path" => @note,
                 "digest" => digest,
                 "old_text" => "b = 1",
                 "new_text" => "b = 2",
                 "__call" => other
               })
    end

    test "an external change between the siblings", %{root: root, digest: digest} do
      assert {:ok, _} = edit(root, digest, {"a = 1", "a = 2"}, 4, "c1")
      # a formatter, a shell edit: not recorded by anyone
      File.write!(Path.join(root, @note), read(root) <> "# formatted\n")
      external = read(root)

      assert {:error, {:stale_file, _}} = edit(root, digest, {"b = 1", "b = 2"}, 4, "c2")
      assert read(root) == external
    end

    test "an old_text that has become ambiguous", %{root: root} do
      text = "x = 1\ny = 2\nx = 1\n"
      File.write!(Path.join(root, @note), text)
      digest = Kit.digest(text)

      assert {:ok, _} = edit(root, digest, {"y = 2", "y = 3"}, 4, "c1")
      before = read(root)

      assert {:error, {:stale_file, message}} = edit(root, digest, {"x = 1", "x = 9"}, 4, "c2")
      assert read(root) == before
      assert message =~ "now occurs 2 times"
    end

    test "an old_text a sibling took away", %{root: root, digest: digest} do
      assert {:ok, _} = edit(root, digest, {"a = 1", "a = 2"}, 4, "c1")

      assert {:error, {:stale_file, message}} = edit(root, digest, {"a = 1", "a = 3"}, 4, "c2")
      assert message =~ "no longer matches"
    end

    test "an old_text that overlaps what a sibling wrote", %{root: root, digest: digest} do
      assert {:ok, _} = edit(root, digest, {"a = 1", "a = 22"}, 4, "c1")

      assert {:error, {:stale_file, _}} = edit(root, digest, {"= 22", "= 33"}, 4, "c2")
      assert read(root) =~ "a = 22\n"
    end

    test "replace_all is never rebased", %{root: root, digest: digest} do
      assert {:ok, _} = edit(root, digest, {"a = 1", "a = 2"}, 4, "c1")

      assert {:error, {:stale_file, _}} =
               edit(root, digest, {"= 1", "= 5"}, 4, "c2", %{"replace_all" => true})
    end

    test "the same symbol twice in one turn: the second would drop the first", %{root: root} do
      digest = Kit.digest(read(root, @src))
      assert {:ok, _} = symbol(root, digest, "M.a/0", "  def a, do: 10", 4, "s1")
      before = read(root, @src)

      assert {:error, {:stale_file, _}} =
               symbol(root, digest, "M.a/0", "  def a, do: 99", 4, "s2")

      assert read(root, @src) == before
    end

    test "a symbol that does not exist: the stale refusal, not symbol_not_found", %{root: root} do
      digest = Kit.digest(read(root, @src))
      assert {:ok, _} = symbol(root, digest, "M.a/0", "  def a, do: 10", 4, "s1")

      assert {:error, {:stale_file, _}} =
               symbol(root, digest, "M.zzz/0", "  def z, do: 0", 4, "s2")
    end

    test "a symbol call after a text sibling of the same file", %{root: root} do
      digest = Kit.digest(read(root, @src))

      assert {:ok, _} =
               InVm.execute(root, "apply_edit", %{
                 "path" => @src,
                 "digest" => digest,
                 "old_text" => "def a, do: 1",
                 "new_text" => "def a, do: 10",
                 "__call" => key(4, "t1")
               })

      assert {:error, {:stale_file, _}} =
               symbol(root, digest, "M.b/0", "  def b, do: 20", 4, "s1")
    end
  end

  describe "serialized writers" do
    test "concurrent plain edits from one digest: exactly one applies, the rest are refused", %{
      root: root,
      digest: digest
    } do
      results =
        ~w(a b c d e f)
        |> Task.async_stream(
          fn x ->
            InVm.execute(root, "edit", %{
              "path" => @note,
              "digest" => digest,
              "old_text" => "#{x} = 1",
              "new_text" => "#{x} = 2"
            })
          end,
          max_concurrency: 6,
          ordered: false,
          timeout: 30_000
        )
        |> Enum.map(fn {:ok, r} -> r end)

      assert Enum.count(results, &match?({:ok, _}, &1)) == 1
      assert Enum.count(results, &match?({:error, {:stale_file, _}}, &1)) == 5
      assert length(:binary.matches(read(root), "= 2")) == 1
    end
  end
end
