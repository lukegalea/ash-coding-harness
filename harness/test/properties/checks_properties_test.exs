Code.require_file("../support/properties.exs", __DIR__)

defmodule Harness.Mission.ChecksProperties do
  @moduledoc """
  What a check prints reaches the verdict through `Harness.Mission.Checks.output/1` (`scrub/1`, then `tail/1`) and
  is stored in a Postgres text/JSONB column. Bytes from a child process are not text: a NUL fails the insert
  with no log (one bench run), a cut inside a multi-byte character leaves invalid UTF-8 and the verdict fails to
  JSON-encode (a check's `└─`): an error class the hand-written cases do not reach. The
  hand-written cases in `checks_output_test.exs` pin the two bytes that were met; these say it for every
  byte string, the cap boundary included.

  The generators are built to land on the failure: arbitrary bytes, and strings made of the troublesome
  pieces (NUL, lone continuation bytes, truncated 2/3/4-byte sequences, whole multi-byte characters, a
  JSON-hostile quote or backslash) with filler sized to put the 4,000-byte cut at, before and after a piece.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Harness.Mission.Checks

  @cap 4_000

  # Bytes that are not text, and text that is not ASCII.
  @pieces [
    <<0>>,
    <<0x94>>,
    <<0xFF>>,
    <<0xC3>>,
    <<0xE2, 0x94>>,
    <<0xF0, 0x9F, 0x98>>,
    <<0xC0, 0x80>>,
    <<0xED, 0xA0, 0x80>>,
    "é",
    "└─",
    "😀",
    "\"",
    "\\",
    "\\u0000",
    "\n",
    "\r\n"
  ]

  defp piece,
    do:
      StreamData.one_of([
        StreamData.member_of(@pieces),
        StreamData.string(:printable, max_length: 6)
      ])

  # Pieces and filler, the filler sized so that the cut (`size - 4,000`) lands anywhere near the pieces.
  defp awkward do
    gen all before <- StreamData.list_of(piece(), max_length: 30),
            filler <-
              StreamData.one_of([StreamData.integer(0..9_000), StreamData.integer(3_980..4_020)]),
            filler_char <- StreamData.member_of(["z", "é", "└", "😀"]),
            after_ <- StreamData.list_of(piece(), max_length: 30) do
      IO.iodata_to_binary([
        before,
        String.duplicate(filler_char, div(filler, byte_size(filler_char))),
        after_
      ])
    end
  end

  defp output_bytes do
    StreamData.one_of([StreamData.binary(max_length: 6_000), awkward(), awkward()])
  end

  defp plan(label, gate_runs), do: Harness.Properties.plan("Checks: " <> label, gate_runs)

  property "output/1 is always valid UTF-8, NUL-free, JSON-encodable and within the cap" do
    {seed, runs} = plan("output is text", 500)

    check all out <- output_bytes(), initial_seed: seed, max_runs: runs do
      text = Checks.output(out)

      assert is_binary(text)

      assert String.valid?(text),
             "invalid UTF-8 reached the verdict: #{inspect(text, limit: 30, binaries: :as_binaries)}"

      refute String.contains?(text, <<0>>), "a NUL byte reached the verdict"
      assert byte_size(text) <= @cap
      assert {:ok, json} = Jason.encode(%{"output" => text})
      assert Jason.decode!(json) == %{"output" => text}
    end
  end

  property "output/1 keeps the end of the scrubbed output, cutting only the head, only on a character boundary" do
    {seed, runs} = plan("tail keeps the end", 500)

    check all out <- output_bytes(), initial_seed: seed, max_runs: runs do
      scrubbed = Checks.scrub(out)
      text = Checks.output(out)

      assert String.ends_with?(scrubbed, text)

      if byte_size(scrubbed) <= @cap do
        assert text == scrubbed, "output at or under the cap is kept whole"
      else
        # at most the three continuation bytes of one cut character are given up beyond the cap
        assert byte_size(text) >= @cap - 3
      end
    end
  end

  property "tail/1 of any text is valid text: the cut never lands inside a character" do
    {seed, runs} = plan("tail on text", 500)

    check all parts <-
                StreamData.list_of(StreamData.string(:utf8, max_length: 40), max_length: 400),
              initial_seed: seed,
              max_runs: runs do
      text = Enum.join(parts)
      tail = Checks.tail(text)

      assert String.valid?(tail)
      assert byte_size(tail) <= @cap
      assert String.ends_with?(text, tail)
      assert byte_size(tail) >= min(byte_size(text), @cap) - 3
    end
  end

  property "scrub/1 leaves text alone and is idempotent; what it cannot keep it names" do
    {seed, runs} = plan("scrub", 500)

    check all out <- output_bytes(), initial_seed: seed, max_runs: runs do
      scrubbed = Checks.scrub(out)

      assert String.valid?(scrubbed)
      refute String.contains?(scrubbed, <<0>>)
      assert Checks.scrub(scrubbed) == scrubbed

      if String.valid?(out) and not String.contains?(out, <<0>>) do
        assert scrubbed == out, "valid, NUL-free text must be untouched"
      end

      # every NUL is still there, as a visible escape
      nuls = for <<0 <- out>>, do: 0
      escapes = length(String.split(scrubbed, "\\u0000")) - 1
      assert escapes >= length(nuls)
    end
  end
end
