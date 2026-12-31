#!/usr/bin/env bash
# Run the account's socket-only Postgres cluster from its data directory.
set -euo pipefail

: "${PGDATA:?PGDATA must name the cluster data directory}"
: "${PG_BIN:?PG_BIN must name the Postgres bin directory}"

exec "$PG_BIN/postgres" -D "$PGDATA" -c "config_file=$PGDATA/postgresql.conf"
