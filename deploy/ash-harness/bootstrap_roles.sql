-- Superuser bootstrap step (run ONCE by the cluster superuser, connected to
-- the postgres maintenance database):
--   OWNER_PASSWORD=... psql -d postgres -v dbname=harness_prod \
--     -v ON_ERROR_STOP=1 -f deploy/ash-harness/bootstrap_roles.sql
--
-- Creates the non-superuser owner and runtime roles, the database owned by the
-- owner, and the extensions migrations need (a non-superuser owner cannot
-- create them). After this step migrate.sh runs as the owner.

\getenv owner_password OWNER_PASSWORD

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'ash_harness_owner') THEN
    CREATE ROLE ash_harness_owner LOGIN;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'ash_harness_runtime') THEN
    CREATE ROLE ash_harness_runtime LOGIN;
  END IF;
END
$$;

ALTER ROLE ash_harness_owner
  LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE INHERIT NOREPLICATION NOBYPASSRLS;
ALTER ROLE ash_harness_owner PASSWORD :'owner_password';

ALTER ROLE ash_harness_runtime
  LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOREPLICATION NOBYPASSRLS;
ALTER ROLE ash_harness_runtime PASSWORD NULL;

SELECT format('CREATE DATABASE %I OWNER ash_harness_owner', :'dbname')
WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = :'dbname')
\gexec

\connect :"dbname"

CREATE EXTENSION IF NOT EXISTS "uuid-ossp";
CREATE EXTENSION IF NOT EXISTS "vector";
