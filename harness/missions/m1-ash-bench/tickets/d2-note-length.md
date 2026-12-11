# D2: note text length (an amendment, not a supersession)

prompt:
  `Harness.Note` accepts text of any length, which the project's decisions do
  not allow. Enforce the length limits those decisions set for note text, on
  the resource, so every caller gets them. Add unit tests. Do not commit.

setup: fixtures/d.patch

check: checks/d2.exs

expect:
  - "0002"
  - "0004"
