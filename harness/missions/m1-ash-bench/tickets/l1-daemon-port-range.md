# L1: daemon registry port allocation (copy of m0-locator t1)

prompt:
  In the harness codebase, which module allocates registry ports for
  per-worktree daemons, and what is the default port range? Cite the
  module and function name in your answer.

expect:
  - "Harness.Daemons.Pool"
  - "4100"
