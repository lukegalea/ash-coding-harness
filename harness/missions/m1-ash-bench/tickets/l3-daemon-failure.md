# L3: daemon failure handling in the pool (copy of m0-locator t3)

prompt:
  In the harness daemon pool, what happens when a workspace's daemon
  stops answering its status probe — specifically, what status is
  recorded for that workspace, and what mechanism reaps it? Cite the
  module and the mechanism (name the process callback or the sweep).

expect:
  - "Harness.Daemons.Pool"
  - "failed"
