# H11: an induced clause is proposed twice, and an unknown id crashes obscurely

prompt:
  Two defects in `Harness.Induction.CoderPrompts`. (1) `induce/3` is meant
  to skip a clause the instructions already state, whatever the case,
  punctuation and spacing the instructions use; today a clause whose
  sentence the instructions carry is proposed anyway. (2) `apply_block/3` given an
  entry whose id is not a declared clause crashes with a `KeyError`; it
  should raise an `ArgumentError` whose message names the id. Fix both with
  the smallest changes. Do not commit.

setup: fixtures/h11.patch

check: checks/h11.exs
