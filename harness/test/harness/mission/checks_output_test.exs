defmodule Harness.Mission.ChecksOutputTest do
  # What a check prints is kept as the last 4,000 bytes. The cut must not land inside a
  # multi-byte character, and bytes that are not text (invalid UTF-8, NUL) must not reach
  # the verdict: the f3 check's compile warning has `└─` in it, the cut left invalid UTF-8,
  # JSON encoding raised "invalid byte 0x94", and the done-check read it as `insufficient`.
  use ExUnit.Case, async: false

  alias Harness.Mission.Checks

  @cap 4_000

  describe "tail/1 (unit)" do
    test "output at or under the cap is kept whole" do
      assert Checks.tail("short") == "short"
      exact = String.duplicate("a", @cap)
      assert Checks.tail(exact) == exact
    end

    for {char, width} <- [{"é", 2}, {"└", 3}, {"😀", 4}], offset <- 1..(width - 1) do
      test "a cut #{offset} byte(s) into a #{width}-byte character leaves valid UTF-8" do
        char = unquote(char)
        width = unquote(width)
        offset = unquote(offset)
        out = String.duplicate("a", 100) <> char <> String.duplicate("z", @cap - (width - offset))

        # The cut starts `offset` bytes into `char`.
        assert byte_size(out) - @cap == 100 + offset
        tail = Checks.tail(out)
        assert String.valid?(tail)
        assert byte_size(tail) <= @cap
        assert String.ends_with?(tail, "z")
        assert {:ok, _} = Jason.encode(%{"output" => tail})
      end
    end
  end

  describe "scrub/1 (unit)" do
    test "invalid UTF-8 becomes U+FFFD, a NUL becomes a visible escape, text is untouched" do
      scrubbed = Checks.scrub(<<"ok ", 0x94, 0xFF, 0, " └─ end"::binary>>)
      assert String.valid?(scrubbed)
      refute String.contains?(scrubbed, <<0>>)
      assert scrubbed =~ "�"
      assert scrubbed =~ "\\u0000"
      assert scrubbed =~ "└─ end"
      assert Checks.scrub("plain └─ text") == "plain └─ text"
    end
  end

  describe "Checks.run/2 on a real probe (the path the done-check takes)" do
    setup do
      dir = Harness.TestTmp.setup_dir("harness-checks-output")
      File.mkdir_p!(Path.join(dir, "harness"))

      File.write!(
        Path.join(dir, "harness/mix.exs"),
        "defmodule OutProbe.MixProject do\n  use Mix.Project\n  def project, do: [app: :out_probe, version: \"0.0.0\"]\nend\n"
      )

      %{tmp_dir: dir}
    end

    defp probe(dir, name, source) do
      File.write!(Path.join(dir, "harness/#{name}.exs"), source)
      Checks.run(dir, [%{"kind" => "probe", "id" => name, "script" => "#{name}.exs"}])
    end

    # `mix run` prints a little of its own around a script's output, so the cut is calibrated
    # on the real raw output instead of assumed: run the script with no trailing filler to
    # learn where `char` sits and how long the raw output is, then add exactly enough filler
    # for the 4,000-byte cut to start `offset` bytes into `char`.
    defp raw(dir, source) do
      File.write!(Path.join(dir, "harness/raw.exs"), source)

      {out, 0} =
        System.cmd("mix", ["run", "raw.exs"],
          cd: Path.join(dir, "harness"),
          stderr_to_stdout: true
        )

      out
    end

    defp source(char, filler),
      do:
        ~s|IO.write(String.duplicate("a", 100) <> "#{char}" <> String.duplicate("z", #{filler}))\n|

    defp calibrated(dir, char, offset) do
      # The first `mix run` in a fresh project prints a one-off line while it sets up its
      # build directory, which later runs do not: warm up first so every run is alike.
      _ = raw(dir, ~s|IO.write("")\n|)
      bare = raw(dir, source(char, 0))
      {char_start, _} = :binary.match(bare, char)
      filler = @cap + char_start + offset - byte_size(bare)
      assert filler >= 0
      {source(char, filler), char_start}
    end

    for {char, width} <- [{"é", 2}, {"└", 3}, {"😀", 4}], offset <- 1..(width - 1) do
      test "a probe whose output is cut #{offset} byte(s) into a #{width}-byte character", %{
        tmp_dir: dir
      } do
        char = unquote(char)
        width = unquote(width)
        offset = unquote(offset)
        {source, char_start} = calibrated(dir, char, offset)

        # The calibration holds: the cut starts exactly `offset` bytes into `char`.
        full = raw(dir, source)
        assert :binary.part(full, char_start, width) == char
        assert byte_size(full) - @cap - char_start == offset

        assert [check] = probe(dir, "cut_#{width}_#{offset}", source)
        assert check["exit"] == 0
        assert String.valid?(check["output"])
        assert byte_size(check["output"]) <= @cap
        assert {:ok, _} = Jason.encode(check)
      end
    end

    test "output that is invalid UTF-8 and holds a NUL is made storable", %{tmp_dir: dir} do
      assert [check] =
               probe(
                 dir,
                 "bad_bytes",
                 ~S|IO.binwrite(:stdio, <<"before ", 0x94, 0xFF, 0, " after">>)| <> "\n"
               )

      assert String.valid?(check["output"])
      refute String.contains?(check["output"], <<0>>)
      assert check["output"] =~ "before"
      assert check["output"] =~ "after"
      assert {:ok, _} = Jason.encode(check)
    end

    test "the compile warning that broke the f3 check, long enough to be cut", %{tmp_dir: dir} do
      warning = "warning: unused variable x\n  └─ lib/ash_agent_tools/thing.ex:12:5\n"
      source = ~s|IO.write(String.duplicate(#{inspect(warning)}, 120))\n|

      assert [check] = probe(dir, "box_warning", source)
      assert String.valid?(check["output"])
      assert check["output"] =~ "└─ lib/ash_agent_tools/thing.ex:12:5"
      assert {:ok, _} = Jason.encode(check)
    end
  end
end
