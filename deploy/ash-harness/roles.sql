-- Runtime grants for the harness account deployment.
-- Run as the non-superuser database owner (ash_harness_owner) against the target
-- database, after bootstrap_roles.sql created the roles and migrations created
-- the schema. Idempotent.

REVOKE ALL ON SCHEMA public FROM ash_harness_runtime;
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
GRANT USAGE ON SCHEMA public TO ash_harness_runtime;

DO $$
BEGIN
  EXECUTE format('REVOKE ALL ON DATABASE %I FROM PUBLIC', current_database());
  EXECUTE format('GRANT CONNECT ON DATABASE %I TO ash_harness_runtime', current_database());
END
$$;

GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO ash_harness_runtime;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO ash_harness_runtime;

-- Runtime DML only: no schema changes, no trigger changes, no migration table writes.
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON TABLE schema_migrations FROM ash_harness_runtime;
GRANT SELECT ON TABLE schema_migrations TO ash_harness_runtime;

ALTER DEFAULT PRIVILEGES FOR ROLE ash_harness_owner IN SCHEMA public
  GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO ash_harness_runtime;
ALTER DEFAULT PRIVILEGES FOR ROLE ash_harness_owner IN SCHEMA public
  GRANT USAGE, SELECT ON SEQUENCES TO ash_harness_runtime;
