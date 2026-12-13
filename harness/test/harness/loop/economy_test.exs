defmodule Harness.Loop.EconomyTest do
  use ExUnit.Case, async: false

  alias Harness.Loop.Economy

  setup do
    prior = Application.fetch_env(:harness, :economy)

    on_exit(fn ->
      case prior do
        {:ok, v} -> Application.put_env(:harness, :economy, v)
        :error -> Application.delete_env(:harness, :economy)
      end
    end)
  end

  test "default (config unset) is economy-1 with both stopping lines" do
    Application.delete_env(:harness, :economy)
    assert Economy.version() =~ "economy-1"
    assert Economy.prompt() =~ "Verify once, narrowly"
    assert Economy.prompt() =~ "Stop when the task is done"
  end

  test "config :economy \"2\" is economy-1 minus exactly those two lines" do
    Application.delete_env(:harness, :economy)
    one = Economy.prompt()
    Application.put_env(:harness, :economy, "2")
    two = Economy.prompt()

    assert Economy.version() =~ "economy-2"
    refute two =~ "Verify once"
    refute two =~ "Stop when the task is done"
    assert two =~ "When a test fails"

    body = fn t -> t |> String.split("\n") |> Enum.drop(2) end
    dropped = body.(one) -- body.(two)
    assert length(dropped) == 2
    assert Enum.all?(dropped, &(&1 =~ "Verify once" or &1 =~ "Stop when"))
  end

  test "an unknown variant is an error, not a silent default" do
    Application.put_env(:harness, :economy, "3")
    assert_raise ArgumentError, fn -> Economy.prompt() end
  end
end
