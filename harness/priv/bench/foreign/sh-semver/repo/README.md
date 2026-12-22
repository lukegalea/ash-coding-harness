# semver

A small command for release scripts.

```
bin/semver bump minor 1.4.2      # 1.5.0
bin/semver bump patch 2.0.0-rc.1 # 2.0.0
```

Run the tests with `make test`. A test case is one line of `tests/cases.txt`:
the arguments, ` => `, then the expected output, or `exit N` for a refusal.
