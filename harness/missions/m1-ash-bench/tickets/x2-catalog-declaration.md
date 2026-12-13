# X2: rename Harness.Action.Catalog.fetch/1 to declaration_for/1

prompt:
  Rename the public function `Harness.Action.Catalog.fetch/1` (it looks a verb
  up and returns `{:ok, declaration}` or a teaching `{:error, message}`) to
  `declaration_for/1`: same behaviour, same results, the old name gone. Update
  every call site, in other modules and inside `Harness.Action.Catalog`
  itself (some calls are qualified, some piped, some local), and the
  documentation that mentions it. Do not touch other functions that merely
  share the name `fetch` (`Map.fetch/2`, `Keyword.fetch/2` and the like). The
  suite must stay green and the code must compile without new warnings. Do
  not commit.

check: checks/x2.exs
