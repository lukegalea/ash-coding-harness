# D3: note follow-up (a superseded ADR next to its successor)

prompt:
  Owners want to mark notes that need follow-up, settable when a note is
  recorded, and to tell which notes need it. Model it on `Harness.Note` the
  way this project decided, generate the migration and add unit tests. Do not
  commit.

setup: fixtures/d.patch

check: checks/d3.exs

expect:
  - "0003"
