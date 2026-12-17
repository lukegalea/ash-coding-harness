# Check for c1-test-output-pair: the two test-output defects of h3 (the suite classifier) and h12 (the
# setup_all report), in two files of two modules, each checked exactly as its own ticket checks it.
Code.require_file(Path.join(__DIR__, "_helper_v2.exs"))

h3_steps =
  (fn ->
    # Check for h3-suite-classifier: only ExUnit failure headers name failing test files.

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

    [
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
    ]
  end).()

h12_steps =
  (fn ->
    # Check for h12-setup-error: a run that dies in setup_all reports why, and its tail is not compiler warnings.

    alias Harness.Tools.TestReport

    setup_failed = """
        warning: Some.Dep.call/1 is undefined (module Some.Dep is not available)
        │
     12 │   Some.Dep.call(x)
        │            ~
        │
        └─ (dep 0.1.0) lib/dep.ex:12:5: Dep.run/1

    Running ExUnit with seed: 1, max_cases: 8

      1) Harness.NoteTest: failure on setup_all callback, all tests have been invalidated
         ** (RuntimeError) harness test database is not migrated (notes.tag missing): run `MIX_ENV=test mix ecto.migrate` first
         stacktrace:
           test/harness/note_test.exs:20: Harness.NoteTest.__ex_unit_setup_all_0/1

    Finished in 0.06 seconds (0.00s async, 0.06s sync)
    """

    only_warnings = """
        warning: only noise
        │
        └─ (dep 0.1.0) lib/dep.ex:1:1: Dep.run/0
    """

    normal = """
    Running ExUnit with seed: 7, max_cases: 8

    ....
    Finished in 0.1 seconds (0.0s async, 0.1s sync)
    4 tests, 0 failures
    """

    a = TestReport.parse(setup_failed)
    b = TestReport.parse(only_warnings)
    c = TestReport.parse(normal)

    [
      {"no summary is found for the setup_all failure", fn -> a.summary_found == false end},
      {"setup_error carries the cause (got #{inspect(a[:setup_error])})",
       fn -> is_binary(a[:setup_error]) and a[:setup_error] =~ "not migrated (notes.tag missing)" and a[:setup_error] =~ "MIX_ENV=test mix ecto.migrate" end},
      {"setup_error has no stacktrace", fn -> is_binary(a[:setup_error]) and not (a[:setup_error] =~ "stacktrace") end},
      {"the tail drops the compiler warning but keeps the cause", fn -> not (a.tail =~ "warning:") and a.tail =~ "not migrated" end},
      {"a run of nothing but warnings falls back to the raw tail and has no setup_error",
       fn -> b[:setup_error] == nil and b.tail =~ "only noise" end},
      {"a normal run still has its summary and no setup_error", fn -> c.summary_found == true and c[:setup_error] == nil end}
    ]
  end).()

# The steps are `{label, fun}` lists; both lists run, every failing label is reported.
Check2.report("c1-test-output-pair", h3_steps ++ h12_steps)
