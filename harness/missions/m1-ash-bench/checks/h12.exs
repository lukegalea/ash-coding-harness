# Check for h12-setup-error: a run that dies in setup_all reports why, and its tail is not compiler warnings.
Code.require_file(Path.join(__DIR__, "_helper_v2.exs"))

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

Check2.report("h12-setup-error", [
  {"no summary is found for the setup_all failure", fn -> a.summary_found == false end},
  {"setup_error carries the cause (got #{inspect(a[:setup_error])})",
   fn -> is_binary(a[:setup_error]) and a[:setup_error] =~ "not migrated (notes.tag missing)" and a[:setup_error] =~ "MIX_ENV=test mix ecto.migrate" end},
  {"setup_error has no stacktrace", fn -> is_binary(a[:setup_error]) and not (a[:setup_error] =~ "stacktrace") end},
  {"the tail drops the compiler warning but keeps the cause", fn -> not (a.tail =~ "warning:") and a.tail =~ "not migrated" end},
  {"a run of nothing but warnings falls back to the raw tail and has no setup_error",
   fn -> b[:setup_error] == nil and b.tail =~ "only noise" end},
  {"a normal run still has its summary and no setup_error", fn -> c.summary_found == true and c[:setup_error] == nil end}
])
