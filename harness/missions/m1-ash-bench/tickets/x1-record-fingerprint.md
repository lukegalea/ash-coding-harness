# X1: rename Harness.Induction.Record.digest/1 to fingerprint/1

prompt:
  Rename the public function `Harness.Induction.Record.digest/1` to
  `fingerprint/1`: same behaviour, same results, the old name gone. Update
  every call site (the function is aliased differently in different files),
  and the documentation and test names that mention it. Do not touch other
  functions that merely share the name `digest` (`Harness.Induction.Split`,
  `Harness.Memory.Staleness`, `AshAgent.Mission.Approval`, the `digest` field
  of `Harness.Intent.Record`). `corpus_digest/1` and `key/2` keep their names.
  The suite must stay green and the code must compile without new warnings.
  Do not commit.

check: checks/x1.exs
