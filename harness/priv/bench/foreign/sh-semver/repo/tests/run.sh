#!/bin/sh
# Run every case in the files given: `<args> => <expected stdout>` or `<args> => exit <code>`.
# Blank lines and lines starting with # are skipped.
fail=0
count=0
for file in "$@"; do
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*) continue ;; esac
    args=${line%% => *}
    want=${line#* => }
    count=$((count + 1))
    # shellcheck disable=SC2086
    got=$(sh bin/semver $args 2>/dev/null)
    code=$?
    case "$want" in
      "exit "*)
        if [ "$code" != "${want#exit }" ] || [ -n "$got" ]; then
          echo "FAIL: semver $args => exit $code, stdout '$got' (want $want, no output)"
          fail=$((fail + 1))
        fi
        ;;
      *)
        if [ "$code" != 0 ] || [ "$got" != "$want" ]; then
          echo "FAIL: semver $args => '$got' exit $code (want '$want')"
          fail=$((fail + 1))
        fi
        ;;
    esac
  done < "$file"
done
echo "$count cases, $fail failed"
[ "$fail" -eq 0 ] && [ "$count" -gt 0 ]
