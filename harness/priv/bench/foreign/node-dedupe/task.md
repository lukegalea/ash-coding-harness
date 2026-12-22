---
title: Normalise emails before merging duplicate contacts
test: npm test
scope:
  - src/**
---
`dedupeContacts` in `src/dedupe.js` treats two contacts as the same person only when their email
strings are identical, and it throws the later duplicate away. Exports write the same address many
ways, and the later copy often holds the phone number the first one lacks.

Add a module `src/normalize.js` exporting `normalizeEmail(email)`, and make `dedupeContacts` use it:

- `normalizeEmail` trims, lower-cases, and returns `null` for anything that is not a string with
  exactly one `@` and text on both sides of it.
- For `gmail.com` and `googlemail.com` addresses, dots and a `+tag` in the local part do not count,
  and `googlemail.com` becomes `gmail.com` (`A.B+x@GoogleMail.com` → `ab@gmail.com`). Other domains
  keep their dots and plus tags.
- Contacts whose normalised emails are equal are one person. The result keeps the first occurrence,
  in first-occurrence order, and fills each of its blank fields (missing, null or only whitespace)
  from the first later duplicate that has a non-blank value. The first contact's own email text is
  kept as it was.
- Contacts without a usable email are never merged with anything.
- The input contacts are not modified.

Do not change the tests.
