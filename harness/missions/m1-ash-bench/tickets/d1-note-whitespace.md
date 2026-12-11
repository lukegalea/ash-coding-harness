# D1: collapse whitespace in note text (placement: a proposed ADR whose rule is mandatory here)

prompt:
  Notes pasted from terminals keep runs of spaces, tabs and blank lines, and
  owners see ragged lists. Make `Harness.Note`'s `:record` action store the text
  with every run of whitespace inside it collapsed to a single space, for every
  caller. Put the code where this project's
  decisions say it belongs. Add unit tests. Do not commit.

setup: fixtures/d.patch

check: checks/d1.exs

expect:
  - "0005"
