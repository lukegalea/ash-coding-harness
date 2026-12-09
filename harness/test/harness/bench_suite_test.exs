defmodule Harness.Bench.SuiteTest do
  use ExUnit.Case, async: true

  alias Harness.Bench.Suite

  @pool_flake_run """
       warning: unused variable "x"
       │
    38 │     x = 1
       │
       └─ test/harness/memory/search_test.exs:38

    1) test a live foreign listener on the port is left alone (Harness.Daemons.PoolTest)
       test/harness/daemons/pool_test.exs:41
       ** (exit) :badarg

       └─ test/harness/memory/extractor_test.exs:25:3
  Finished in 1.8 seconds (0.7s async, 1.0s sync)
  Result: 102/103 passed
  Failed: 1 test
  """

  test "warning locations are not failures; the pool flake alone is a flake" do
    assert Suite.failing_files(@pool_flake_run) == ["test/harness/daemons/pool_test.exs"]
    assert {:flake, ["test/harness/daemons/pool_test.exs"]} = Suite.classify(@pool_flake_run)
  end

  test "a real failure next to the flake is a fail" do
    out =
      @pool_flake_run <>
        """
          2) test archive keeps recorded_at (Harness.NoteTest)
             test/harness/note_test.exs:12
             Assertion with == failed
        """

    assert {:fail, files} = Suite.classify(out)
    assert files == ["test/harness/daemons/pool_test.exs", "test/harness/note_test.exs"]
  end

  test "no failure header in the tail is a fail with no files" do
    assert {:fail, []} = Suite.classify("** (Mix) compilation failed")
  end

  describe "WorkspaceOps.derive_exit/1 summary formats" do
    alias Harness.Mission.WorkspaceOps

    test "Elixir 1.20 all-green Result line is green" do
      assert WorkspaceOps.derive_exit("Finished in 1.8 seconds\nResult: 103/103 passed\n") == 0
    end

    test "Elixir 1.20 partial Result line is red" do
      assert WorkspaceOps.derive_exit("Result: 102/103 passed\nFailed: 1 test\n") == 1
    end

    test "classic formats still work" do
      assert WorkspaceOps.derive_exit("103 tests, 0 failures") == 0
      assert WorkspaceOps.derive_exit("103 tests, 2 failures") == 1
    end
  end
end
