-- First-init only (the official image runs this once against an empty
-- cluster; the pgdata volume persists afterwards, so wipe it with
-- `bin/devc.sh destroy` to re-run).
--
-- The image's entrypoint already created a superuser `postgres` role from
-- $POSTGRES_USER; guard so a re-init never trips on the existing role.
-- The nix devenv equivalent (initialScript) creates both roles, because
-- nix initdb makes the *OS user* the superuser instead.
DO $$
BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'postgres') THEN
    CREATE ROLE postgres SUPERUSER LOGIN;
  END IF;
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'devenv') THEN
    CREATE ROLE devenv SUPERUSER LOGIN;
  END IF;
END
$$;
CREATE DATABASE harness_dev OWNER postgres;
CREATE DATABASE harness_test OWNER postgres;
CREATE DATABASE ash_agent_test OWNER postgres;
CREATE DATABASE ash_agent_tools_test OWNER postgres;
