---
title: Count words, not whitespace-separated tokens
test: go test ./...
scope:
  - "*.go"
---
`Top` in `wordfreq.go` counts `Go`, `go,` and `GO!` as three different words, and words with the same
count come back in a different order on every run.

What counts as a word, for both `Count` and `Top`:

- A word is a run of Unicode letters and digits. An apostrophe belongs to a word only between two
  letters or digits (`don't`, `it's`, `rock'n'roll`); quotes around a word are not part of it.
  Everything else (spaces, punctuation, hyphens) separates words.
- Words are lower-cased, so `Café` and `CAFÉ` are one word.

`Top(text, n)` returns at most `n` entries, ordered by count, highest first, and alphabetically among
equal counts. When `n` is 0 or negative, or the text has no words, it returns an empty slice.

Leave the command in `cmd/` and the tests as they are.
