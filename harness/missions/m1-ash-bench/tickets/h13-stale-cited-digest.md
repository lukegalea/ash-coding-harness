# H13: a memory record citing a plain file never goes stale

prompt:
  A memory record that cites a file no Ash module owns (a text file, a
  markdown doc) never goes stale: `Harness.Memory.Extractor.cited_digest/1`
  returns nil for it, so `Harness.Memory.Staleness.stale?/1` can never
  report it stale however much the file changes. The digest of a cited file
  should be the one `Harness.Memory.Staleness.digest/2` computes for it. A
  path that cannot be read still has no digest. Find the cause and fix it
  with the smallest change. Do not commit.

setup: fixtures/h13.patch

check: checks/h13.exs
