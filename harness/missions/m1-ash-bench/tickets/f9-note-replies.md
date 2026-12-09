# F9: replies to notes

prompt:
  Notes can now be answered. Add a resource `Harness.NoteReply` (table
  `note_replies`) with a required public string `text`, a required public `note_id`
  that references the note it answers (a real database foreign key), and a public
  creation timestamp `inserted_at`. Give it a `:read` action and a create action
  `:reply` that accepts `text` and `note_id`. Like notes, replies are owners-only.
  On `Harness.Note` add a `replies` relationship, a public aggregate `reply_count`
  (how many replies the note has) and a public aggregate `last_reply_at` (the
  latest reply's creation time, nil when there are none). Register the resource in
  the domain, generate the migration and add unit tests. Do not commit.
