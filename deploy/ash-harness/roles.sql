-- Role SQL for the harness account deployment.
-- Run as the database owner (ash_harness_owner), connected to the target database,
-- after the schema exists. Idempotent.

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'ash_harness_runtime') THEN
    CREATE ROLE ash_harness_runtime LOGIN;
  END IF;
END
$$;

ALTER ROLE ash_harness_runtime
  LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOREPLICATION NOBYPASSRLS;

-- The runtime login authenticates by peer auth on the private Unix socket; it
-- has no password that could be copied into a service environment.
ALTER ROLE ash_harness_runtime PASSWORD NULL;

DO $$
BEGIN
  EXECUTE format('REVOKE ALL ON DATABASE %I FROM PUBLIC', current_database());
  EXECUTE format('GRANT CONNECT ON DATABASE %I TO ash_harness_runtime', current_database());
END
$$;

REVOKE CREATE ON SCHEMA public FROM PUBLIC;
REVOKE CREATE ON SCHEMA public FROM ash_harness_runtime;
GRANT USAGE ON SCHEMA public TO ash_harness_runtime;

GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO ash_harness_runtime;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO ash_harness_runtime;

ALTER DEFAULT PRIVILEGES FOR ROLE ash_harness_owner IN SCHEMA public
  GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO ash_harness_runtime;
ALTER DEFAULT PRIVILEGES FOR ROLE ash_harness_owner IN SCHEMA public
  GRANT USAGE, SELECT ON SEQUENCES TO ash_harness_runtime;

-- No ownership, no TRUNCATE/REFERENCES/TRIGGER privileges for the runtime login.
