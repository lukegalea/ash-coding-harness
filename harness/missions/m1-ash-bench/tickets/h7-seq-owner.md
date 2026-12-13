# H7: the intent record's sequence numbers start over mid-run

prompt:
  `Harness.Intent.Record.from_tool_call/1` numbers a run's records per
  decision point (`seq`, 1-based). Records of one run sometimes come out
  numbered from 1 again in the middle of the run, or with a nil `seq`, and
  `Harness.Intent.RecordTest` fails now and then because of it, more often
  on a loaded machine. Find the cause and fix it with the smallest change,
  without sleeps or retries. Do not commit.

setup: fixtures/h7.patch

check: checks/h7.exs
