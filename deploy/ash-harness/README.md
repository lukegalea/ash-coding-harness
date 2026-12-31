# Harness account deployment

Deployment files for running the harness from its own account and checkout
(`ash-harness`), with its own socket-only Postgres, separate owner and runtime
roles, and systemd user services. Nothing here is host-specific; install the
examples with paths from the host.

## Files

- `ash-harness.service` - user unit for the harness runtime.
- `ash-harness-postgres.service` - user unit for the socket-only Postgres cluster.
- `serve.sh`, `postgres.sh` - small launch wrappers used by those units.
- `migrate.sh` - runs `mix ecto.migrate` as the owner role and applies `roles.sql`
  and `finished_records.sql`. It reads `~/.config/ash-coding-harness/owner-db.env`
  (mode 0600) containing `DB_USER=ash_harness_owner`, `DB_PASSWORD`, `PGDATABASE`,
  `PGPORT` and `HARNESS_DB_SOCKET_DIR`. That file is never in the runtime service
  environment.
- `roles.sql` - creates the non-owner runtime login `ash_harness_runtime` and grants
  it DML only (no schema, trigger, ownership or superuser rights).
- `finished_records.sql` - database triggers: a finished run cannot be deleted or
  changed except post-finish bookkeeping (`modified_on`, `variables._harness_formatting`,
  and the one-time acceptance fields); `evidence`, `drive_acceptances` and
  `drive_landings` are append-only.
- `database_test.sh` - point 4 test, run as the service account. It connects the
  runtime login by peer auth and proves it cannot become the owner, disable triggers,
  or change/delete a finished run, evidence, signed acceptance or landing receipt;
  it also proves the allowed `_harness_formatting` update still works.
- `harness.env.example`, `postgres.env.example`, `postgresql.conf.example`,
  `pg_hba.conf.example`, `pg_ident.conf.example` - host config templates.

## Runtime environment

The service environment holds no owner password, model API key or mesh secret.
The runtime login has no password (peer auth on the private Unix socket). The
model is the free local model by default; cloud keys are never placed in this
file. `HARNESS_LANDING_TO_MAIN` is not set here.

The unit needs `devenv` (and `serve.sh` needs the repo checkout) on the account's
PATH; `PG_BIN`/`DEVENV_BIN` in the env files can name them directly. `bin/harness`
honours `HARNESS_DRIVE_NODE` so this runtime can run beside another copy.
