\set ON_ERROR_STOP on
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL search_path = pg_catalog;
SELECT set_config('enroll.operator', :'operator', true) AS operator_name \gset

DO $$
DECLARE
    login text := current_setting('enroll.operator');
    operator_id oid;
    app oid := 'n8n'::regrole;
    plugin oid := 'openbao_n8n'::regrole;
    db_owner oid := 'pg_database_owner'::regrole;
    admin_id oid := 'postgres'::regrole;
    monitor oid := 'pg_monitor'::regrole;
    readers oid[] := ARRAY['pg_read_all_settings'::regrole, 'pg_read_all_stats'::regrole,
                           'pg_stat_scan_tables'::regrole];
BEGIN
    SELECT oid INTO STRICT operator_id FROM pg_roles WHERE rolname = login;
    IF current_database() <> 'n8n' OR login !~ '^[a-z][a-z0-9_]{0,62}$'
        OR operator_id IN (app, plugin, admin_id, 'alloy'::regrole)
        OR (SELECT count(*) FROM pg_roles WHERE oid IN (operator_id, app, plugin)
            AND rolcanlogin AND rolinherit AND NOT (rolsuper OR rolreplication OR rolbypassrls)
            AND rolcreatedb = (oid = operator_id) AND rolcreaterole = (oid <> app)
            AND rolconnlimit = CASE WHEN oid = app THEN 20 ELSE 4 END) <> 3
    THEN
        RAISE EXCEPTION 'Unexpected database, operator or service login attributes';
    END IF;

    IF EXISTS (
        WITH expected(roleid, member, grantor, admin_option, inherit_option, set_option) AS (
            VALUES
                (monitor, operator_id, admin_id, false, true, true),
                (app, operator_id, admin_id, true, false, false),
                (app, operator_id, operator_id, false, false, true),
                (plugin, operator_id, admin_id, true, false, false),
                (plugin, operator_id, operator_id, false, false, true),
                (app, plugin, operator_id, true, false, false)
            UNION ALL
            SELECT unnest(readers), monitor, admin_id, false, true, true
        ), actual AS (
            SELECT roleid, member, grantor, admin_option, inherit_option, set_option
            FROM pg_auth_members WHERE member IN (operator_id, app, plugin, monitor)
               OR member = ANY(readers)
               OR roleid IN (operator_id, app, plugin)
        )
        (TABLE expected EXCEPT TABLE actual) UNION ALL (TABLE actual EXCEPT TABLE expected)
    ) THEN
        RAISE EXCEPTION 'Unexpected operator or rotation memberships';
    END IF;

    IF NOT has_database_privilege(operator_id, 'postgres', 'CONNECT')
        OR NOT has_database_privilege(plugin, 'postgres', 'CONNECT')
        OR EXISTS (SELECT FROM pg_database d, aclexplode(coalesce(datacl, acldefault('d', datdba)))
            WHERE datname IN ('postgres', 'template1') AND grantee <> datdba
              AND NOT (datname = 'postgres' AND NOT is_grantable AND (
                  (grantee = 0 AND privilege_type = 'TEMPORARY') OR
                  (grantee IN (operator_id, plugin, 'alloy'::regrole) AND privilege_type = 'CONNECT'))))
        OR EXISTS (SELECT FROM pg_database WHERE datname IN ('postgres', 'template1')
            AND datdba <> admin_id)
        OR NOT EXISTS (SELECT FROM pg_database WHERE datname = 'n8n'
            AND datdba = app AND datacl IS NOT NULL AND datallowconn)
        OR EXISTS (SELECT FROM pg_database, aclexplode(datacl)
            WHERE datname = 'n8n' AND grantee <> app)
        OR NOT has_database_privilege(app, 'n8n', 'CONNECT')
        OR NOT has_database_privilege(app, 'n8n', 'CREATE')
    THEN
        RAISE EXCEPTION 'Unexpected database ownership or access';
    END IF;

    IF NOT EXISTS (SELECT FROM pg_namespace WHERE nspname = 'public'
            AND nspowner = db_owner AND nspacl IS NOT NULL)
        OR NOT has_schema_privilege(app, 'public', 'USAGE')
        OR NOT has_schema_privilege(app, 'public', 'CREATE')
        OR EXISTS (SELECT FROM pg_namespace, aclexplode(nspacl)
            WHERE nspname = 'public' AND grantee <> db_owner
              AND NOT (grantee = 0 AND privilege_type = 'USAGE' AND NOT is_grantable))
        OR EXISTS (SELECT FROM pg_class WHERE relnamespace = 'public'::regnamespace
            AND relkind IN ('r','p','v','m','S','f') AND relowner <> app)
        OR EXISTS (SELECT FROM pg_class, aclexplode(relacl)
            WHERE relnamespace = 'public'::regnamespace AND grantee <> app)
        OR EXISTS (SELECT FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid,
            aclexplode(a.attacl) WHERE c.relnamespace = 'public'::regnamespace AND grantee <> app)
        OR EXISTS (SELECT FROM pg_default_acl, aclexplode(defaclacl)
            WHERE defaclrole = app AND defaclnamespace IN (0, 'public'::regnamespace) AND grantee <> app)
    THEN
        RAISE EXCEPTION 'Unexpected n8n schema ownership or object access';
    END IF;
END $$;
ROLLBACK;
