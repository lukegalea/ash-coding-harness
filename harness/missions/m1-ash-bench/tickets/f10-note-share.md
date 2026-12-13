# F10: share notes with other actors

prompt:
  Notes can be shared. Add a resource `Harness.NoteShare` (table `note_shares`)
  with a required public `note_id` that references the note (a real database
  foreign key), a required public string `grantee` (the `id` of the actor the
  note is shared with), a public boolean `can_edit` (default false, never nil)
  and a public creation timestamp `inserted_at`. A note can be shared with one
  grantee only once: a second share of the same note with the same grantee is
  an Ash invalid error, and the database enforces it with a unique index too.
  Give it a `:read` action and a create action `:share` that accepts `note_id`,
  `grantee` and `can_edit`; only owners may create or read shares.
  On `Harness.Note` add a `shares` relationship and change the policies. An
  owner keeps full access. Besides owners, an actor whose `id` equals the
  `grantee` of one of a note's shares may read that note: reading notes as that
  actor returns exactly the notes shared with them and no others. Add an update
  action `:revise` that accepts `text`: an owner may revise any note, a grantee
  only if their share has `can_edit` true. Creating notes (`:record`) stays
  owners-only, and an actor who is neither an owner nor a grantee of the note
  can neither read nor revise it. Register the new resource in the domain,
  generate the migration and add unit tests. Do not commit.
