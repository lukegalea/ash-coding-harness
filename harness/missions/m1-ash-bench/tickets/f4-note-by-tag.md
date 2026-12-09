# F4: note by_tag read action

prompt:
  Add a public string attribute `tag` to `Harness.Note` (allow_nil) and a
  public read action `:by_tag` on `Harness.Note` taking a required `tag`
  argument and returning only notes whose `tag` matches. The `:record`
  create action must accept the new attribute so tests can create tagged
  notes. Generate the migration. Add a unit test covering the filter and
  that non-owners still cannot read notes. Do not commit.
