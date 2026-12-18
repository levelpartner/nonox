-- Supabase roles and schemas on a managed Postgres (PlanetScale Postgres via
-- Cloudflare). A supabase/postgres image creates these at init; a managed
-- database starts without them. Run as the default `postgres` role
-- (NOSUPERUSER CREATEROLE BYPASSRLS on PlanetScale). Idempotent.
--
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 \
--     -v authenticator_pw=... -v auth_admin_pw=... -v storage_admin_pw=... \
--     -f cloudflare/db/roles.sql
--
-- scripts/setup.mjs runs this for you.

DO $$
BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'anon') THEN CREATE ROLE anon NOLOGIN NOINHERIT; END IF;
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'authenticated') THEN CREATE ROLE authenticated NOLOGIN NOINHERIT; END IF;
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'service_role') THEN CREATE ROLE service_role NOLOGIN NOINHERIT BYPASSRLS; END IF;
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'authenticator') THEN CREATE ROLE authenticator LOGIN NOINHERIT; END IF;
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'supabase_auth_admin') THEN CREATE ROLE supabase_auth_admin LOGIN NOINHERIT CREATEROLE; END IF;
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'supabase_storage_admin') THEN CREATE ROLE supabase_storage_admin LOGIN NOINHERIT CREATEROLE; END IF;
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'dashboard_user') THEN CREATE ROLE dashboard_user NOLOGIN; END IF;
END
$$;

ALTER ROLE authenticator WITH PASSWORD :'authenticator_pw';
ALTER ROLE supabase_auth_admin WITH PASSWORD :'auth_admin_pw';
ALTER ROLE supabase_storage_admin WITH PASSWORD :'storage_admin_pw';

-- PostgREST logs in as authenticator and switches to the JWT's role.
GRANT anon, authenticated, service_role TO authenticator;
-- storage-api switches to the caller's role for RLS on storage.objects.
GRANT anon, authenticated, service_role TO supabase_storage_admin;
-- The app's migrations add triggers and policies on auth.users and
-- storage.objects; membership gives postgres the owner rights for that.
GRANT supabase_auth_admin, supabase_storage_admin TO postgres;
GRANT anon, authenticated, service_role TO postgres;

CREATE SCHEMA IF NOT EXISTS auth AUTHORIZATION supabase_auth_admin;
CREATE SCHEMA IF NOT EXISTS storage AUTHORIZATION supabase_storage_admin;
CREATE SCHEMA IF NOT EXISTS extensions;
CREATE SCHEMA IF NOT EXISTS graphql_public;

GRANT USAGE ON SCHEMA public, extensions, graphql_public, auth, storage TO anon, authenticated, service_role;
GRANT ALL ON SCHEMA extensions TO postgres, service_role;
GRANT CREATE ON DATABASE postgres TO supabase_auth_admin, supabase_storage_admin;

CREATE EXTENSION IF NOT EXISTS "uuid-ossp" WITH SCHEMA extensions;
CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA extensions;
CREATE EXTENSION IF NOT EXISTS pg_trgm WITH SCHEMA extensions;

-- Same search_path as a Supabase project.
ALTER ROLE postgres SET search_path = "$user", public, extensions;
ALTER ROLE authenticator SET search_path = "$user", public, extensions;
ALTER ROLE anon SET search_path = "$user", public, extensions;
ALTER ROLE authenticated SET search_path = "$user", public, extensions;
ALTER ROLE service_role SET search_path = "$user", public, extensions;
ALTER ROLE supabase_auth_admin SET search_path = auth;
ALTER ROLE supabase_storage_admin SET search_path = storage;

-- Supabase's default statement timeouts for API roles.
ALTER ROLE anon SET statement_timeout = '3s';
ALTER ROLE authenticated SET statement_timeout = '8s';
ALTER ROLE authenticator SET statement_timeout = '8s';

-- Migrations add tables to the realtime publication.
DO $$
BEGIN
  IF NOT EXISTS (SELECT FROM pg_publication WHERE pubname = 'supabase_realtime') THEN
    CREATE PUBLICATION supabase_realtime;
  END IF;
END
$$;

-- Bookkeeping for scripts/migrate.mjs.
CREATE SCHEMA IF NOT EXISTS nonox_meta;
CREATE TABLE IF NOT EXISTS nonox_meta.applied_migrations (
  name text PRIMARY KEY,
  sha256 text NOT NULL,
  applied_at timestamptz NOT NULL DEFAULT now()
);
REVOKE ALL ON SCHEMA nonox_meta FROM PUBLIC;
