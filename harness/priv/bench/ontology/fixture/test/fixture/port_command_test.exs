defmodule Fixture.Port.CommandTest do
  use ExUnit.Case, async: true

  alias Fixture.Port.Command

  @wording %{"CQ-1.01" => "When was {item} last received?"}
  @params ~s({"item":"https://p2p.invalid/s/item/PO1_10"})

  defp argv(cq \\ "CQ-1.01", params \\ @params, flags \\ []), do: flags ++ [cq, params]

  defp answering(value, refs) do
    fn question, _deadline ->
      assert question["id"] == "CQ-1.01"
      assert question["text"] == "When was https://p2p.invalid/s/item/PO1_10 last received?"
      {:ok, %{"answer" => %{"answer" => value, "refs" => refs, "gap" => nil}}}
    end
  end

  test "an answer is printed with its evidence, exit 0, one JSON document" do
    {code, out} = Command.run(argv(), wording: @wording, runner: answering("2024-03-01", ["a"]))

    assert code == 0
    assert Jason.decode!(out) == %{"answer" => "2024-03-01", "evidence" => ["a"]}
  end

  test "the same call prints the same bytes" do
    run = fn ->
      Command.run(argv(), wording: @wording, runner: answering("2024-03-01", ["a", "b"]))
    end

    assert run.() == run.()
  end

  test "an unknown cq-id is exit 4 and the runner is never called" do
    runner = fn _q, _d -> flunk("the asker was called") end
    assert {4, out} = Command.run(argv("CQ-9.99"), wording: @wording, runner: runner)
    assert %{"error" => %{"code" => "unknown_subject"}} = Jason.decode!(out)
  end

  test "bad parameters, a missing hole and an unknown flag are exit 2 and call nothing" do
    runner = fn _q, _d -> flunk("the asker was called") end

    for call <- [
          argv("CQ-1.01", "nope"),
          argv("CQ-1.01", "{}"),
          argv("CQ-1.01", @params, ["--nope", "1"]),
          ["CQ-1.01"]
        ] do
      assert {2, out} = Command.run(call, wording: @wording, runner: runner)
      assert %{"error" => %{"code" => "invalid_params"}} = Jason.decode!(out)
    end
  end

  test "no wording table is exit 2; an unreadable one is exit 1" do
    assert {2, _} = Command.run(argv(), runner: fn _, _ -> flunk("called") end)

    assert {1, out} =
             Command.run(argv("CQ-1.01", @params, ["--wording", "/nonexistent/table.json"]),
               runner: fn _, _ -> flunk("called") end
             )

    assert %{"error" => %{"code" => "internal"}} = Jason.decode!(out)
  end

  test "a runner that fails is exit 1, with the reason on stdout as an error object" do
    assert {1, out} =
             Command.run(argv(),
               wording: @wording,
               runner: fn _, _ -> {:error, "refused: not approved"} end
             )

    assert %{"error" => %{"code" => "internal", "message" => "refused: not approved"}} =
             Jason.decode!(out)
  end

  test "a step that never returns is cut off at the limit and prints a failed gap, exit 0" do
    runner = fn _q, _d -> Process.sleep(:infinity) end

    assert {0, out} =
             Command.run(argv("CQ-1.01", @params, ["--timeout", "0"]),
               wording: @wording,
               runner: runner,
               grace_ms: 50
             )

    assert Jason.decode!(out) == %{"answer" => nil, "evidence" => [], "gap" => "failed"}
  end

  test "the limit is passed to the asker in milliseconds, 150 s by default" do
    test = self()

    runner = fn question, deadline ->
      send(test, {:deadline, deadline})
      answering("x", []).(question, deadline)
    end

    assert {0, _} = Command.run(argv(), wording: @wording, runner: runner)
    assert_received {:deadline, 150_000}

    assert {0, _} =
             Command.run(argv("CQ-1.01", @params, ["--timeout", "20"]),
               wording: @wording,
               runner: runner
             )

    assert_received {:deadline, 20_000}
  end
end
