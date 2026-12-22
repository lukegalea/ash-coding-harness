---
title: Fix slugify for accents, repeated separators and max_length
test: python3 -m unittest discover -s tests -t .
scope:
  - slugify/**
---
`slugify()` in `slugify/core.py` produces broken slugs. `slugify("Crème Brûlée")` returns
`"cr-me-br-l-e"` instead of `"creme-brulee"`, `slugify("  many   spaces  ")` returns a string full
of hyphens instead of `"many-spaces"`, and `slugify("the quick brown fox", max_length=12)` returns
`"the-quick-br"`.

A slug is the words of the text, lower-cased, joined by `separator`:

- Accented letters become their base letter (é → e, ü → u, ç → c). Letters listed in
  `slugify/translit.py` use that table (ß → ss, ø → o, æ → ae).
- A word is a run of ASCII letters and digits; everything else separates words. The slug never has
  two separators in a row and never starts or ends with one. Text with no letters or digits gives `""`.
- With `max_length`, the slug is at most that many characters and keeps whole words: drop words from
  the end until it fits. Only when the first word alone is longer than the limit is that word cut to
  the limit.

Fix the implementation; do not change the tests.
