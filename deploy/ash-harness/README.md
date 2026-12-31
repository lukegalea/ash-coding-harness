# Harness account deployment

Deployment files for running the harness from its own account and checkout
(`ash-harness`), with its own socket-only Postgres, separate owner and runtime
roles, and systemd user services. Nothing here is host-specific; install the
examples with paths from the host.

## Files

- `ash-harness.service` - user unit for the harness runtime.
- `ash-harness-postgres.service` - user unit for the socket-only Postgres cluster.
- `serve.sh`, `postgres.sh` - small launch wrappers used by those units.
- `migrate.sh` - runs `mix ecto.migrate` as the non-superuser owner role and applies
  `roles.sql` and `finished_records.sql`. The owner credential file stays with the
  owner and is given on standard input:
  `sudo -n -u ash-harness .../migrate.sh < owner-db.env`. It contains
  `DB_USER=ash_harness_owner`, `DB_PASSWORD`, `PGDATABASE`, `PGPORT` and
  `HARNESS_DB_SOCKET_DIR`; nothing is left at rest in the service account.
- `bootstrap_roles.sql` - superuser step run ONCE on a fresh cluster: creates the
  non-superuser owner `ash_harness_owner` and runtime `ash_harness_runtime`, the
  database owned by the owner, and the `uuid-ossp`/`vector` extensions. Run it as
  the cluster superuser connected to `postgres` with `OWNER_PASSWORD` set and
  `-v dbname=<db>`. Start the cluster with a socket-only `pg_hba.conf` that admits
  only the superuser, run this bootstrap, then install
  `pg_hba.conf.example` and reload; the example rejects every login except owner
  and runtime, so the superuser bootstrap cannot run after it is installed.
- `roles.sql` - run by the non-superuser owner: grants the runtime login DML only
  (no schema, trigger, ownership, superuser or `schema_migrations` write rights).
- `finished_records.sql` - database triggers: a finished run cannot be deleted or
  changed except post-finish bookkeeping (`modified_on`, `variables._harness_formatting`,
  and the one-time acceptance fields); `evidence`, `drive_acceptances` and
  `drive_landings` are append-only.
- `database_test.sh` - point 4 test, run as the service account with the owner
  credential file on standard input. It connects the runtime login by peer auth
  and proves it cannot become the owner, disable triggers, or change/delete a
  finished run, evidence, signed acceptance or landing receipt; it also proves the
  two-step acceptance write succeeds once, a second change to it is refused, and
  the allowed `_harness_formatting` update still works.
- `harness.env.example`, `postgres.env.example`, `postgresql.conf.example`,
  `pg_hba.conf.example`, `pg_ident.conf.example` - host config templates.

## Runtime environment

The service environment holds no owner password, model API key or mesh secret.
The runtime login has no password (peer auth on the private Unix socket). The
model is the free local model by default; cloud keys are never placed in this
file. `HARNESS_LANDING_TO_MAIN` is not set here.

The unit needs `devenv` (and `serve.sh` needs the repo checkout) on the account's
PATH; `PG_BIN`/`DEVENV_BIN` in the env files can name them directly. `bin/harness`
honours `HARNESS_DRIVE_NODE` so this runtime can run beside another copy. The
service environment includes the `HARNESS_SANDBOX_SSH_*` placeholders and sets
`HARNESS_CLOSED_CHILD_VIEW=required`; a malformed `HARNESS_DAEMON_PORT_RANGE`
refuses to start instead of falling back to another copy's ports.

## Limit of the account boundary

The service account also owns the database's files, so these guards stop mistakes
and a leaked login, not code that runs as `ash-harness` outside the closed view.
The closed view must therefore not be optional in this service: `required` refuses
a run asking explicitly for the open view and defaults an unset one to closed.
