# H8: a routed edit that failed afterwards is counted as discretion

prompt:
  The intent ratio reads too low. `Harness.Intent.Record.from_tool_call/1`
  records every failed `apply_edit` call as a `discretion.fallback` with no
  mechanism, the same as a route rejection (an error that starts with
  `apply_edit_route:`). But when the router did decide and the call failed
  afterwards (a stale file digest, an unavailable workspace), the decision
  was deterministic: only a route rejection is discretion. Such a call stays
  at `apply_edit.route` with outcome `:error`, and
  `Harness.Intent.Ratio.query/2` counts it as resolved. Find the places that
  decide this and fix them with the smallest change. Do not commit.

setup: fixtures/h8.patch

check: checks/h8.exs
