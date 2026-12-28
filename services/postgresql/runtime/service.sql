\set ON_ERROR_STOP on
SET search_path = pg_catalog;
SELECT set_config('enroll.app', :'app', false);
SELECT set_config('enroll.create_missing', :'create_missing'::boolean::text, false);
DO $$
DECLARE
    app text := current_setting('enroll.app');
    plugin text := 'openbao_' || app;
BEGIN
    IF app NOT IN ('n8n', 'talos') OR current_database() <> 'postgres' THEN
        RAISE EXCEPTION 'Use an approved application on postgres';
    END IF;
    IF EXISTS (
        SELECT FROM pg_database d, aclexplode(coalesce(datacl, acldefault('d', datdba))) a
        WHERE datname IN ('postgres', 'template1') AND grantee = 0 AND privilege_type = 'CONNECT'
    ) THEN
        RAISE EXCEPTION 'Complete operator setup first';
    END IF;
    IF NOT EXISTS (SELECT FROM pg_database WHERE datname = app) THEN
        IF NOT current_setting('enroll.create_missing')::boolean THEN
            RAISE EXCEPTION 'Missing database; adoption cannot create objects';
        END IF;
        EXECUTE format('CREATE ROLE %I LOGIN CONNECTION LIMIT 20', app);
        EXECUTE format('CREATE ROLE %I LOGIN CREATEROLE CONNECTION LIMIT 4', plugin);
        EXECUTE format('GRANT %I TO %I WITH ADMIN TRUE, INHERIT FALSE, SET FALSE', app, plugin);
        EXECUTE format('GRANT CONNECT ON DATABASE postgres TO %I', plugin);
    END IF;
    IF (SELECT count(*) FROM pg_roles WHERE rolname IN (app, plugin)
        AND rolcanlogin AND NOT (rolsuper OR rolcreatedb OR rolreplication OR rolbypassrls)
        AND rolcreaterole = (rolname = plugin)
        AND rolconnlimit = CASE WHEN rolname = plugin THEN 4 ELSE 20 END) <> 2
        OR NOT has_database_privilege(plugin, 'postgres', 'CONNECT')
        OR has_database_privilege(app, 'postgres', 'CONNECT')
        OR NOT EXISTS (SELECT FROM pg_auth_members WHERE member = plugin::regrole
            AND roleid = app::regrole AND admin_option AND NOT inherit_option AND NOT set_option)
        OR EXISTS (SELECT FROM pg_auth_members WHERE member = app::regrole
            OR (member = plugin::regrole AND
                (roleid <> app::regrole OR NOT admin_option OR inherit_option OR set_option)))
    THEN
        RAISE EXCEPTION 'Unexpected login or rotation privileges; stop for review';
    END IF;
END $$;

SELECT NOT EXISTS (SELECT FROM pg_database WHERE datname = :'app') AS create_db \gset
\if :create_db
CREATE DATABASE :"app" OWNER :"app" ALLOW_CONNECTIONS false;
BEGIN;
REVOKE ALL ON DATABASE :"app" FROM PUBLIC;
ALTER DATABASE :"app" ALLOW_CONNECTIONS true;
COMMIT;
\endif

\connect :app
BEGIN;
SET LOCAL search_path = pg_catalog;
\if :create_db
REVOKE ALL ON SCHEMA public FROM PUBLIC;
ALTER SCHEMA public OWNER TO :"app";
\endif
DO $$
DECLARE
    owner_id oid := current_database()::regrole;
BEGIN
    IF NOT has_database_privilege(owner_id, current_database(), 'CONNECT')
        OR NOT has_database_privilege(owner_id, current_database(), 'CREATE')
        OR NOT has_schema_privilege(owner_id, 'public', 'USAGE')
        OR NOT has_schema_privilege(owner_id, 'public', 'CREATE')
        OR NOT EXISTS (SELECT FROM pg_database WHERE datname = current_database()
        AND datdba = owner_id AND datacl IS NOT NULL)
        OR NOT EXISTS (SELECT FROM pg_namespace WHERE nspname = 'public'
            AND nspowner = owner_id AND nspacl IS NOT NULL)
        OR EXISTS (SELECT FROM pg_database, aclexplode(datacl)
            WHERE datname = current_database() AND grantee <> owner_id
              AND NOT (current_database() = 'talos' AND grantee IS NOT DISTINCT FROM to_regrole('talos_observer')::oid
                       AND privilege_type = 'CONNECT' AND NOT is_grantable))
        OR EXISTS (SELECT FROM pg_namespace, aclexplode(nspacl)
            WHERE nspname = 'public' AND grantee <> owner_id
              AND NOT (current_database() = 'talos' AND grantee IS NOT DISTINCT FROM to_regrole('talos_observer')::oid
                       AND privilege_type = 'USAGE' AND NOT is_grantable))
    THEN
        RAISE EXCEPTION 'Unexpected database or public schema owner or grants';
    END IF;
END $$;
COMMIT;
