# F11: keep a history of a note's text

prompt:
  Keep a history of what a note used to say. Add a resource
  `Harness.NoteRevision` (table `note_revisions`) with a required public
  `note_id` that references the note (a real database foreign key), a required
  public integer `number`, a required public string `text` and a public
  creation timestamp `inserted_at`; the pair (`note_id`, `number`) is unique,
  in the database too. It has a `:read` action; reading is owners-only like
  notes, and nothing outside the note's own actions creates revisions. On
  `Harness.Note` add a `revisions` relationship, a public aggregate
  `revision_count`, and two update actions.
  `:revise` accepts `text`. When the new text differs from the current one, the
  note's OLD text is stored as its next revision (numbers 1, 2, 3, ... per
  note) in the same transaction as the update; when the text is the same,
  nothing is stored and nothing changes. `:restore` takes a required integer
  argument `number` and sets the note's text to that revision's text; the text
  it replaces is stored as the next revision as well. A number the note has no
  revision for is an Ash invalid error and nothing changes. Only owners may
  call either action. Register the resource in the domain, generate the
  migration and add unit tests. Do not commit.
