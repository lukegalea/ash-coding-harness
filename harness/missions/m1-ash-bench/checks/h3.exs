# Check for h3-suite-classifier: only ExUnit failure headers name failing test files.
Code.require_file(Path.join(__DIR__, "_helper_v2.exs"))

alias Harness.Bench.Suite

pool = "test/harness/daemons/pool_test.exs"

flake_run = """
     warning: unused variable "x"
     │
  38 │     x = 1
     │
     └─ test/harness/memory/search_test.exs:38

  1) test a live foreign listener on the port is left alone (Harness.Daemons.PoolTest)
     test/harness/daemons/pool_test.exs:41
     ** (exit) :badarg

     warning: variable "y" is unused
     └─ test/harness/memory/extractor_test.exs:25:3
Finished in 1.8 seconds (0.7s async, 1.0s sync)
Result: 102/103 passed
Failed: 1 test
"""

real_next_to_flake =
  flake_run <>
    """
      2) test archive keeps recorded_at (Harness.NoteTest)
         test/harness/note_test.exs:12
         Assertion with == failed
    """

stack_run = """
  1) test routes a file (Harness.Loop.ObjectionsTest)
     test/harness/loop/objections_test.exs:30
     ** (RuntimeError) boom
     stacktrace:
       test/support/helper_test.exs:99: (test)
       test/harness/other_test.exs:7: (test)
"""

two_same = """
  1) test a (Harness.ATest)
     test/harness/a_test.exs:5
     boom

  2) test b (Harness.ATest)
     test/harness/a_test.exs:9
     boom
"""

Check2.report("h3-suite-classifier", [
  {"warning locations are not failures", fn -> Suite.failing_files(flake_run) == [pool] end},
  {"the pool flake alone is a flake", fn -> Suite.classify(flake_run) == {:flake, [pool]} end},
  {"a real failure next to the flake is a fail, in order",
   fn -> Suite.classify(real_next_to_flake) == {:fail, [pool, "test/harness/note_test.exs"]} end},
  {"stack-trace lines are not failures",
   fn -> Suite.failing_files(stack_run) == ["test/harness/loop/objections_test.exs"] end},
  {"the same file twice is listed once", fn -> Suite.failing_files(two_same) == ["test/harness/a_test.exs"] end},
  {"warnings alone are a fail with no files",
   fn ->
     warn_only = "   └─ test/harness/memory/search_test.exs:38\n** (Mix) compilation failed"
     Suite.failing_files(warn_only) == [] and Suite.classify(warn_only) == {:fail, []}
   end}
])
