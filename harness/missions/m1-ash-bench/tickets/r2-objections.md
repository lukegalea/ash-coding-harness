# R2: objections routing-gate regression (Ash files no longer classified)

prompt:
  The routing gate in `Harness.Loop.Objections` has a regression:
  Ash-declaring files are no longer classified as Ash files, so
  `test/harness/bench/r2_objections_test.exs` fails. Diagnose and fix it
  with the smallest change so that test and the existing objections suite
  pass.

setup: fixtures/r2.patch

check: suite
