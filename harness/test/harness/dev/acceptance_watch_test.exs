defmodule Harness.Dev.AcceptanceWatchTest do
  # The A/B bench's mission arm has no person to decide a run the done-condition parked for
  # review. Watching must end there (for that arm only), not hold the ticket to the cap.
  use ExUnit.Case, async: true

  alias Harness.Dev.Acceptance

  defp parked(blocked_on) do
    %{
      id: "run-1",
      status: :waiting,
      blocked_on: blocked_on,
      error_code: nil,
      step_count: 7,
      tool_call_count: 12
    }
  end

  @past DateTime.add(~U[2026-01-01 00:00:00Z], 0)

  test "with :review terminal, a run waiting on review ends the watch as it stands" do
    run = parked(:review)

    out =
      ExUnit.CaptureIO.capture_io(fn ->
        assert Acceptance.do_watch(run, @past, [:review]) == run
      end)

    assert out =~ "blocked_on: :review"
  end

  test "without it, :review keeps being polled (the plain arms are unchanged)" do
    assert_raise RuntimeError, ~r/did not finish within the watch window/, fn ->
      Acceptance.do_watch(parked(:review), @past)
    end
  end

  test "the host-parked reasons still end the watch, with or without the option" do
    for reason <- [:budget, :limit, :human, :needs_person] do
      run = parked(reason)

      ExUnit.CaptureIO.capture_io(fn ->
        assert Acceptance.do_watch(run, @past) == run
        assert Acceptance.do_watch(run, @past, [:review]) == run
      end)
    end
  end

  test "terminal statuses return at once" do
    for status <- [:completed, :failed, :cancelled] do
      run = %{id: "run-2", status: status}
      assert Acceptance.do_watch(run, @past, [:review]) == run
    end
  end
end
