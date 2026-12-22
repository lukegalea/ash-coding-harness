---
title: Make semver bump reset lower fields, release pre-releases and refuse bad versions
test: make test
scope:
  - bin/semver
---
`bin/semver bump` gives wrong versions: `bump minor 1.2.3` prints `1.3.3` and `bump major 1.2.3`
prints `2.2.3`. It also accepts anything as a version.

Required behaviour of `bin/semver bump <major|minor|patch> <version>`:

- A version is `MAJOR.MINOR.PATCH`, optionally followed by `-` and a pre-release: dot-separated
  identifiers, each a non-empty run of letters, digits and hyphens. The three numbers are
  non-negative integers without leading zeros (`0` is fine, `01` is not). No `v` prefix.
- Bumping a release: `patch` adds one to PATCH; `minor` adds one to MINOR and sets PATCH to 0;
  `major` adds one to MAJOR and sets MINOR and PATCH to 0.
- Bumping a pre-release releases it when the bump reaches it: `patch` of `1.2.3-rc.1` is `1.2.3`;
  `minor` of `1.2.0-rc.1` is `1.2.0` but `minor` of `1.2.5-rc.1` is `1.3.0`; `major` of
  `2.0.0-beta` is `2.0.0` but `major` of `2.1.0-beta` is `3.0.0`.
- The result is printed on stdout, nothing else. An invalid version prints a message on stderr and
  exits 2, with nothing on stdout. A wrong command line keeps exiting 64 with the usage on stderr.

The script must stay POSIX `sh` (the tests run it with `sh`). Do not change the tests or the Makefile.
