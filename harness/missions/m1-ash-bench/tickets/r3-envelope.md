# R3: mission envelope ignores the step budget

prompt:
  `Harness.Mission.Envelope.consume/2` no longer honours the step budget:
  a mission can run past its `steps` limit, so
  `test/harness/bench/r3_envelope_test.exs` fails. Fix it with the
  smallest change.

setup: fixtures/r3.patch

check: suite
