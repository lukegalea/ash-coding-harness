#!/usr/bin/env bash
# Run database migrations as the owner role, using the owner credential file.
# The credential file is separate from the runtime service environment and is
# sourced only by this command.
set -euo pipefail

ROOT="${ASH_HARNESS_ROOT:-$HOME/ash-coding-harness}"
OWNER_ENV="${ASH_HARNESS_OWNER_ENV:-$HOME/.config/ash-coding-harness/owner-db.env}"
DEVENV="${DEVENV_BIN:-devenv}"

set -a
# shellcheck disable=SC1090
. "$OWNER_ENV"
set +a

: "${DB_USER:=ash_harness_owner}"
: "${PGDATABASE:?PGDATABASE must be set in the owner credential file}"
: "${PGPORT:?PGPORT must be set in the owner credential file}"
: "${HARNESS_DB_SOCKET_DIR:?HARNESS_DB_SOCKET_DIR must be set in the owner credential file}"
: "${DB_PASSWORD:?DB_PASSWORD must be set in the owner credential file}"

export DB_USER PGDATABASE PGPORT HARNESS_DB_SOCKET_DIR DB_PASSWORD
export MIX_ENV="${MIX_ENV:-prod}"

PSQL="${PG_BIN:+$PG_BIN/psql}"
PSQL="${PSQL:-psql}"
URL_ARGS=(-h "$HARNESS_DB_SOCKET_DIR" -p "$PGPORT" -U "$DB_USER" -d "$PGDATABASE" -v ON_ERROR_STOP=1)

cd "$ROOT"
"$DEVENV" shell -- bash -c 'cd harness && mix ecto.migrate'

PGPASSWORD="$DB_PASSWORD" "$PSQL" "${URL_ARGS[@]}" -f "$ROOT/deploy/ash-harness/roles.sql"
PGPASSWORD="$DB_PASSWORD" "$PSQL" "${URL_ARGS[@]}" -f "$ROOT/deploy/ash-harness/finished_records.sql"

echo "migrations, role SQL and finished-record guards applied to $PGDATABASE"
