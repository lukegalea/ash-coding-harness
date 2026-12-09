# H5: the suite fails now and then in the mission tests

prompt:
  The suite fails intermittently in `Harness.Mission.MissionsTest`, in a
  different test each time, with `{:ok, :skipped}` where `{:ok, :queued}` was
  expected. It passes on a rerun, and it happens more often on slower
  machines. Find the cause and make the suite stable: without changing what
  the tests assert, without sleeps or retries, and without changing the code
  those tests exercise. Do not commit.

setup: fixtures/h5.patch

check: checks/h5.exs
