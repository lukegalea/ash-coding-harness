defmodule Harness.Tools.TestReportTest do
  use ExUnit.Case, async: true

  alias Harness.Tools.TestReport

  @failing """
      warning: AshDecisions.Table.evaluate/2 is undefined (module AshDecisions.Table is not available or is yet to be defined)
      │
   12 │     AshDecisions.Table.evaluate(t, x)
      │
      └─ lib/ash_agent_tools/decisions.ex:12:5: AshAgentTools.Decisions.run/1

  ........

    1) test a live foreign listener on the port is left alone (Harness.Daemons.PoolTest)
       test/harness/daemons/pool_test.exs:41
       ** (exit) :badarg
       code: {pid, port} = spawn_ready_stub(4321)
       stacktrace:
         (kernel 10.6.3.4) inet_tcp.erl:193: :inet_tcp.listen/2
         test/harness/daemons/pool_test.exs:73: Harness.Daemons.PoolTest.spawn_ready_stub/1

    2) test priority defaults to 0 (Harness.NoteTest)
       test/harness/note_test.exs:12
       Assertion with == failed
       code:  assert note.priority == 0
       left:  nil
       right: 0
       stacktrace:
         test/harness/note_test.exs:14: (test)

  ....
  Finished in 2.5 seconds (1.0s async, 1.4s sync)

  Result: 112/114 passed, 3 skipped, 147 excluded
  Failed: 2 tests
  """

  test "reads failures and the 1.20 summary, never the warnings" do
    report = TestReport.parse(@failing)

    assert %{passed: 112, total: 114, failed: 2, skipped: 3, excluded: 147, summary_found: true} =
             report

    assert [first, second] = report.failures

    assert first == %{
             test: "a live foreign listener on the port is left alone",
             module: "Harness.Daemons.PoolTest",
             file: "test/harness/daemons/pool_test.exs",
             line: 41,
             message: "** (exit) :badarg\ncode: {pid, port} = spawn_ready_stub(4321)"
           }

    assert second.file == "test/harness/note_test.exs"
    assert second.line == 12
    assert second.message =~ "left:  nil"
    refute second.message =~ "stacktrace"
    refute Map.has_key?(report, :tail)
  end

  test "an all-green 1.20 run" do
    assert %{passed: 22, total: 22, failed: 0, failures: []} =
             TestReport.parse("....\nFinished in 0.1 seconds\n\nResult: 22 passed\n")
  end

  test "the classic summary" do
    assert %{passed: 101, total: 103, failed: 2, excluded: 1} =
             TestReport.parse(
               "Finished in 1 second\n8 doctests, 103 tests, 2 failures, 1 excluded\n"
             )
  end

  test "a setup_all failure reports its cause, and the tail drops compiler warnings" do
    output = """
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

    report = TestReport.parse(output)
    refute report.summary_found
    assert report.setup_error =~ "not migrated (notes.tag missing)"
    assert report.setup_error =~ "MIX_ENV=test mix ecto.migrate"
    refute report.setup_error =~ "stacktrace"
    refute report.tail =~ "warning:"
    assert report.tail =~ "not migrated"
  end

  test "a no-summary run with nothing but warnings falls back to the raw tail" do
    output = """
        warning: only noise
        │
        └─ (dep 0.1.0) lib/dep.ex:1:1: Dep.run/0
    """

    report = TestReport.parse(output)
    assert report.setup_error == nil
    assert report.tail =~ "only noise"
  end

  test "a run that never reached the tests reports the compile error and a tail" do
    out = """
    Compiling 3 files (.ex)
    error: undefined variable "x"
      lib/harness/note.ex:20

    ** (CompileError) lib/harness/note.ex: cannot compile module Harness.Note (errors have been logged)
    """

    report = TestReport.parse(out)
    refute report.summary_found
    assert report.compile_error =~ ~s(undefined variable "x")
    assert report.tail =~ "CompileError"
  end

  test "failures beyond the cap are counted, not listed" do
    block = fn i -> "  #{i}) test t#{i} (M)\n     test/m_test.exs:#{i}\n     boom\n" end
    out = Enum.map_join(1..25, "\n", block) <> "\nResult: 0/25 passed\n"
    report = TestReport.parse(out)
    assert length(report.failures) == 20
    assert report.failures_truncated == 5
  end
end
