\set ON_ERROR_STOP on
BEGIN;
SET LOCAL search_path = pg_catalog;
SELECT set_config('enroll.operator', :'operator', true);
\if :fresh
CREATE ROLE :"operator" LOGIN CONNECTION LIMIT 4;
GRANT pg_monitor TO :"operator";
REVOKE CONNECT ON DATABASE postgres, template1 FROM PUBLIC;
GRANT CONNECT ON DATABASE postgres TO :"operator";
\endif

DO $$
DECLARE
    login text := current_setting('enroll.operator');
BEGIN
    IF login !~ '^[a-z][a-z0-9_]{0,62}$' OR NOT EXISTS (
        SELECT FROM pg_roles WHERE rolname = login AND rolcanlogin AND rolconnlimit = 4
          AND NOT (rolsuper OR rolcreatedb OR rolcreaterole OR rolreplication OR rolbypassrls)
          AND pg_has_role(oid, 'pg_monitor', 'USAGE')
          AND NOT EXISTS (SELECT FROM pg_auth_members WHERE member = pg_roles.oid
              AND (roleid <> 'pg_monitor'::regrole OR admin_option))
          AND has_database_privilege(oid, 'postgres', 'CONNECT')
    ) OR EXISTS (
        SELECT FROM pg_database d, aclexplode(coalesce(datacl, acldefault('d', datdba))) a
        WHERE datname IN ('postgres', 'template1') AND grantee = 0 AND privilege_type = 'CONNECT'
    ) THEN
        RAISE EXCEPTION 'Check operator identity, monitoring grants and maintenance database access';
    END IF;
END $$;
COMMIT;
