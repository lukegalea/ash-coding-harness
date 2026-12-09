# H4: the daemon pool parks a run on a workspace that no longer exists

prompt:
  When a run's workspace directory has been removed (teardown deleted it but a
  registry row or a leftover daemon survives), `Harness.Daemons.Pool.ensure_running/2`
  neither fails nor returns promptly: it keeps probing a port nothing will
  ever bind, for the whole boot timeout, and records a failed row the next
  run reuses; if a leftover daemon still listens on the port it adopts it and
  serves a deleted tree. A run parked this way spends a quarter of an hour on
  every tool call. A vanished workspace should be reported as such at once
  (`{:error, {:workspace_missing, path}}`), without touching a daemon that is
  not this workspace's own. Find the cause and fix it with the smallest
  change. Do not commit.

setup: fixtures/h4.patch

check: checks/h4.exs
