\set ON_ERROR_STOP on
BEGIN;
SET LOCAL search_path = pg_catalog;
DO $$
BEGIN
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'alloy') THEN
        CREATE ROLE alloy LOGIN CONNECTION LIMIT 2;
    END IF;
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'alloy' AND rolcanlogin
        AND rolconnlimit = 2 AND NOT (rolsuper OR rolcreatedb OR rolcreaterole OR rolreplication OR rolbypassrls))
        OR EXISTS (SELECT FROM pg_auth_members WHERE member = 'alloy'::regrole)
    THEN
        RAISE EXCEPTION 'Check Alloy login and memberships';
    END IF;
    IF NOT has_database_privilege('alloy', 'postgres', 'CONNECT') THEN
        GRANT CONNECT ON DATABASE postgres TO alloy;
    END IF;
    IF NOT has_function_privilege('alloy', 'pg_catalog.pg_ls_waldir()', 'EXECUTE') THEN
        GRANT EXECUTE ON FUNCTION pg_catalog.pg_ls_waldir() TO alloy;
    END IF;
END $$;
COMMIT;
