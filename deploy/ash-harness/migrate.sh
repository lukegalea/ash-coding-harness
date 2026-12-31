#!/usr/bin/env bash
# Run database migrations as the owner role. The owner credential file stays
# with the owner and is given on standard input:
#   sudo -n -u ash-harness .../migrate.sh < owner-db.env
# Nothing is left at rest in the service account.
set -euo pipefail

ROOT="${ASH_HARNESS_ROOT:-$HOME/ash-coding-harness}"
DEVENV="${DEVENV_BIN:-devenv}"

if [ -t 0 ]; then
  echo "migrate.sh: give the owner credential file on standard input" >&2
  exit 2
fi

set -a
# shellcheck disable=SC1090
eval "$(cat)"
set +a

: "${DB_USER:=ash_harness_owner}"
: "${PGDATABASE:?PGDATABASE must be set in the owner credential file}"
: "${PGPORT:?PGPORT must be set in the owner credential file}"
: "${HARNESS_DB_SOCKET_DIR:?HARNESS_DB_SOCKET_DIR must be set in the owner credential file}"
: "${DB_PASSWORD:?DB_PASSWORD must be set in the owner credential file}"

export DB_USER PGDATABASE PGPORT HARNESS_DB_SOCKET_DIR
export ASH_HARNESS_DB_PASSWORD="$DB_PASSWORD"
export MIX_ENV="${MIX_ENV:-prod}"

PSQL="${PG_BIN:+$PG_BIN/psql}"
PSQL="${PSQL:-psql}"
URL_ARGS=(-h "$HARNESS_DB_SOCKET_DIR" -p "$PGPORT" -U "$DB_USER" -d "$PGDATABASE" -v ON_ERROR_STOP=1)

cd "$ROOT"
# devenv's own shell exports its Postgres variables; put the owner's back on
# top for this migration process.
"$DEVENV" shell -- env \
  DB_USER="$DB_USER" \
  PGDATABASE="$PGDATABASE" \
  PGPORT="$PGPORT" \
  HARNESS_DB_SOCKET_DIR="$HARNESS_DB_SOCKET_DIR" \
  MIX_ENV="$MIX_ENV" \
  bash -c 'export DB_PASSWORD="${ASH_HARNESS_DB_PASSWORD:?}"; cd harness && mix ecto.migrate'

PGPASSWORD="$DB_PASSWORD" "$PSQL" "${URL_ARGS[@]}" -f "$ROOT/deploy/ash-harness/roles.sql"
PGPASSWORD="$DB_PASSWORD" "$PSQL" "${URL_ARGS[@]}" -f "$ROOT/deploy/ash-harness/finished_records.sql"

echo "migrations, role SQL and finished-record guards applied to $PGDATABASE"
