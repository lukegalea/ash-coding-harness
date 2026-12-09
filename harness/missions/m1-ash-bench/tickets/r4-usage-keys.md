# R4: model-call usage reported with string keys is lost

prompt:
  A provider that reports token usage with string keys (`"input_tokens"`,
  `"output_tokens"`, `"cached_tokens"`) is no longer counted or costed: the span
  attributes of its model calls carry no token counts and the registry cost is
  wrong, so `test/harness/bench/r4_usage_test.exs` fails. Diagnose and fix it with
  the smallest change so that test and the existing telemetry and registry suites
  pass.

setup: fixtures/r4.patch

check: suite
