# H1: the daemon pool stalls after it has looked at a port

prompt:
  A listener that serves one connection at a time (a test stub, a wedged
  daemon) stops answering anyone else after the daemon pool has looked at its
  port: the pool's own next request to it waits for that listener's read
  timeout, so `Harness.Daemons.Pool.ensure_running/2` against such a listener
  is far slower than against any other. Find the cause and fix it with the
  smallest change. Do not change what the pool does otherwise. Do not commit.

setup: fixtures/h1.patch

check: checks/h1.exs
