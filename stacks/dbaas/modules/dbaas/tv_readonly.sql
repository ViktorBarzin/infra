-- tv_readonly: the read-only login on the tv database, for tv contributors
-- who read live data from the devvm (emo, approved by Viktor 2026-12-10).
-- Run by null_resource.pg_tv_readonly (tv_readonly.tf) as the superuser
-- through psql, once on create and again whenever this file changes, so
-- every statement is safe to run twice.
--
-- The role is created with no password, so it cannot log in until the Vault
-- static role pg-tv-readonly (stacks/vault app_db_roles.tf) sets one.

SELECT 'CREATE ROLE tv_readonly LOGIN CONNECTION LIMIT 2'
  WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'tv_readonly')\gexec

-- CONNECTION LIMIT 2: one psql session and one script fit. The limit is a
-- row in docs/agents/databases.md, "Connection ceiling".
ALTER ROLE tv_readonly NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS NOINHERIT LOGIN CONNECTION LIMIT 2;

-- Sessions start read-only. A session can turn that off, but it has no grant
-- to write with. The timeouts keep a runaway query or a forgotten open
-- transaction from holding the live database.
ALTER ROLE tv_readonly SET default_transaction_read_only = on;
ALTER ROLE tv_readonly SET statement_timeout = '120s';
ALTER ROLE tv_readonly SET idle_in_transaction_session_timeout = '5min';

GRANT CONNECT ON DATABASE tv TO tv_readonly;
-- No temporary tables. The owner tv keeps TEMPORARY through its own grant
-- (GRANT ALL PRIVILEGES in main.tf, null_resource.pg_tv_db).
REVOKE TEMPORARY ON DATABASE tv FROM PUBLIC, tv_readonly;

\c tv
-- Schema public holds every tv table.
GRANT USAGE ON SCHEMA public TO tv_readonly;
GRANT SELECT ON ALL TABLES IN SCHEMA public TO tv_readonly;
-- The tv server applies its schema as tv at startup, so the tables it adds
-- later are readable too.
ALTER DEFAULT PRIVILEGES FOR ROLE tv IN SCHEMA public GRANT SELECT ON TABLES TO tv_readonly;
