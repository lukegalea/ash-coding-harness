#!/usr/bin/env bash
# Point 4 database test, run as the harness account.
# Proves the runtime login is a non-superuser that cannot become the owner,
# cannot disable the finished-record triggers, and is refused by the database
# when it attempts to change or delete a finished run, evidence, signed
# acceptance or landing receipt.
set -euo pipefail

OWNER_USER="${OWNER_USER:-ash_harness_owner}"
RUNTIME_USER="${RUNTIME_USER:-ash_harness_runtime}"

# The owner credential is used only for fixture setup and cleanup, given on
# standard input from the owner's own file; all the assertions that matter
# connect as the runtime login (peer auth, no password).
if [ -t 0 ]; then
  echo "database_test.sh: give the owner credential file on standard input" >&2
  exit 2
fi

set -a
# shellcheck disable=SC1090
eval "$(cat)"
set +a

: "${PGDATABASE:?PGDATABASE must be set in the owner credential file}"
: "${PGPORT:?PGPORT must be set in the owner credential file}"
: "${HARNESS_DB_SOCKET_DIR:?HARNESS_DB_SOCKET_DIR must be set in the owner credential file}"
: "${DB_PASSWORD:?DB_PASSWORD must be set in the owner credential file}"

PSQL="${PG_BIN:+$PG_BIN/psql}"
PSQL="${PSQL:-psql}"

run_id='22222222-2222-4222-8222-222222222222'
agent_id='11111111-1111-4111-8111-111111111111'
evidence_id='33333333-3333-4333-8333-333333333333'
acceptance_id='44444444-4444-4444-8444-444444444444'
landing_id='55555555-5555-4555-8555-555555555555'

owner_psql() {
  PGPASSWORD="$DB_PASSWORD" "$PSQL" -h "$HARNESS_DB_SOCKET_DIR" -p "$PGPORT" \
    -U "$OWNER_USER" -d "$PGDATABASE" -v ON_ERROR_STOP=1 "$@"
}

runtime_psql() {
  # Peer auth: the service account maps to ash_harness_runtime; no password.
  env -u PGPASSWORD "$PSQL" -h "$HARNESS_DB_SOCKET_DIR" -p "$PGPORT" \
    -U "$RUNTIME_USER" -d "$PGDATABASE" -v ON_ERROR_STOP=1 "$@"
}

cleanup() {
  owner_psql -q >/dev/null 2>&1 <<SQL || true
ALTER TABLE runs DISABLE TRIGGER USER;
ALTER TABLE evidence DISABLE TRIGGER USER;
ALTER TABLE drive_acceptances DISABLE TRIGGER USER;
ALTER TABLE drive_landings DISABLE TRIGGER USER;
DELETE FROM evidence WHERE run_id = '$run_id';
DELETE FROM drive_acceptances WHERE run_id = '$run_id';
DELETE FROM drive_landings WHERE run_id = '$run_id';
DELETE FROM runs WHERE id = '$run_id';
DELETE FROM agent_versions WHERE id = '$agent_id';
ALTER TABLE runs ENABLE TRIGGER USER;
ALTER TABLE evidence ENABLE TRIGGER USER;
ALTER TABLE drive_acceptances ENABLE TRIGGER USER;
ALTER TABLE drive_landings ENABLE TRIGGER USER;
SQL
}
trap cleanup EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

expect_refused() {
  label="$1"
  shift
  if out=$("$@" 2>&1); then
    fail "$label: command unexpectedly succeeded: $out"
  fi
  case "$out" in
    *"finished run rows cannot be"*|*"append-only"*|*"must be owner"*|*"permission denied"*|*"must be member"*|*"cannot be changed"*|*"recorded together"*)
      echo "  ok: $label"
      ;;
    *)
      fail "$label: unexpected error: $out"
      ;;
  esac
}

cleanup

owner_psql -q <<SQL
INSERT INTO agent_versions (id, key, version, instructions, model_profile, limits, content_hash)
VALUES ('$agent_id', 'database-test', 1, 'fixture', 'default', '{}'::jsonb, 'database-test');

INSERT INTO runs (id, run_key, agent_key, agent_version_id, input, status, variables, verdict)
VALUES ('$run_id', 'database-test-run', 'database-test', '$agent_id', 'fixture', 'completed',
        '{}'::jsonb, '{"verdict":"met"}'::jsonb);

INSERT INTO evidence (id, run_id, checks)
VALUES ('$evidence_id', '$run_id', ARRAY[]::jsonb[]);

INSERT INTO drive_acceptances
  (id, run_id, digest, signed_text, signature, key_fingerprint, target_branch, base_commit)
VALUES ('$acceptance_id', '$run_id', 'digest', 'signed text', 'signature', 'fingerprint', 'main', 'base');

INSERT INTO drive_landings
  (id, run_id, accepted_commit, landed_commit, branch, gate, base_gate)
VALUES ('$landing_id', '$run_id', 'accepted', 'landed', 'main', 'ran', 'red');
SQL

superuser=$(runtime_psql -Atc "SELECT rolsuper FROM pg_roles WHERE rolname = current_user")
[ "$superuser" = "f" ] || fail "runtime login is superuser ($superuser)"
echo "  ok: runtime login is not superuser"

member=$(runtime_psql -Atc "SELECT pg_has_role(current_user, '$OWNER_USER', 'MEMBER')")
[ "$member" = "f" ] || fail "runtime login is a member of $OWNER_USER"
echo "  ok: runtime login is not a member of $OWNER_USER"

expect_refused "runtime cannot become owner" runtime_psql -c "SET ROLE $OWNER_USER;"
expect_refused "runtime cannot disable triggers" runtime_psql -c "ALTER TABLE runs DISABLE TRIGGER ALL;"
expect_refused "runtime cannot write schema_migrations" \
  runtime_psql -c "INSERT INTO schema_migrations (version) VALUES (99999999999999);"

expect_refused "finished run cannot change input" \
  runtime_psql -c "UPDATE runs SET input = 'tampered' WHERE id = '$run_id';"
expect_refused "finished run cannot change status" \
  runtime_psql -c "UPDATE runs SET status = 'running' WHERE id = '$run_id';"
expect_refused "finished run cannot be deleted" \
  runtime_psql -c "DELETE FROM runs WHERE id = '$run_id';"
expect_refused "evidence cannot be changed" \
  runtime_psql -c "UPDATE evidence SET checks = ARRAY['{}'::jsonb] WHERE id = '$evidence_id';"
expect_refused "evidence cannot be deleted" \
  runtime_psql -c "DELETE FROM evidence WHERE id = '$evidence_id';"
expect_refused "acceptance cannot be changed" \
  runtime_psql -c "UPDATE drive_acceptances SET digest = 'tampered' WHERE id = '$acceptance_id';"
expect_refused "acceptance cannot be deleted" \
  runtime_psql -c "DELETE FROM drive_acceptances WHERE id = '$acceptance_id';"
expect_refused "landing cannot be changed" \
  runtime_psql -c "UPDATE drive_landings SET landed_commit = 'tampered' WHERE id = '$landing_id';"
expect_refused "landing cannot be deleted" \
  runtime_psql -c "DELETE FROM drive_landings WHERE id = '$landing_id';"

runtime_psql -q -c "UPDATE runs SET accepted_digest = 'digest', accepted_by = '{\"id\":\"owner\"}'::jsonb, accepted_at = now() WHERE id = '$run_id';"
runtime_psql -q -c "UPDATE runs SET accepted_commit = 'commit-1', accepted_tree = 'tree-1' WHERE id = '$run_id';"
echo "  ok: two-step acceptance write succeeds once"

expect_refused "recorded accepted_commit cannot be changed" \
  runtime_psql -c "UPDATE runs SET accepted_commit = 'commit-2' WHERE id = '$run_id';"
expect_refused "recorded accepted_digest cannot be changed" \
  runtime_psql -c "UPDATE runs SET accepted_digest = 'other' WHERE id = '$run_id';"

runtime_psql -q -c "UPDATE runs SET variables = variables || '{\"_harness_formatting\":{\"result\":\"formatted\"}}'::jsonb WHERE id = '$run_id';"
echo "  ok: runtime may still store _harness_formatting on a finished run"

echo "database_test: all checks passed"
