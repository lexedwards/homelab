\set ON_ERROR_STOP on
\connect talos
BEGIN;
SET LOCAL search_path = pg_catalog;
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT FROM pg_class
        WHERE oid = 'public._sqlx_migrations'::regclass
          AND relowner = 'talos'::regrole AND relkind = 'r' AND NOT relrowsecurity
    ) THEN
        RAISE EXCEPTION 'Expected the Talos migration ledger';
    END IF;

    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'talos_observer') THEN
        REVOKE EXECUTE ON FUNCTION lo_create(oid), lo_creat(integer), lo_from_bytea(oid, bytea) FROM PUBLIC;
        GRANT EXECUTE ON FUNCTION lo_create(oid), lo_creat(integer), lo_from_bytea(oid, bytea) TO talos;
        CREATE ROLE talos_observer LOGIN CONNECTION LIMIT 2;
        ALTER ROLE talos_observer SET default_transaction_read_only = on;
        ALTER ROLE talos_observer SET search_path = pg_catalog;
        GRANT CONNECT ON DATABASE talos TO talos_observer;
        GRANT USAGE ON SCHEMA public TO talos_observer;
        GRANT SELECT (version, success, checksum) ON public._sqlx_migrations TO talos_observer;
    END IF;
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'talos_observer'
        AND rolcanlogin AND rolconnlimit = 2
        AND NOT (rolsuper OR rolcreatedb OR rolcreaterole OR rolreplication OR rolbypassrls)
        AND rolconfig @> ARRAY['default_transaction_read_only=on','search_path=pg_catalog'])
        OR EXISTS (SELECT FROM pg_auth_members WHERE member = 'talos_observer'::regrole)
        OR NOT has_database_privilege('talos_observer', 'talos', 'CONNECT')
        OR has_database_privilege('talos_observer', 'talos', 'CREATE,TEMP')
        OR NOT has_schema_privilege('talos_observer', 'public', 'USAGE')
        OR has_schema_privilege('talos_observer', 'public', 'CREATE')
        OR EXISTS (SELECT FROM pg_proc WHERE pronamespace = 'pg_catalog'::regnamespace
            AND proname IN ('lo_create', 'lo_creat', 'lo_from_bytea')
            AND has_function_privilege('talos_observer', oid, 'EXECUTE'))
        OR EXISTS (SELECT FROM pg_class c JOIN pg_attribute a ON a.attrelid = c.oid
            WHERE c.relnamespace = 'public'::regnamespace AND c.relkind IN ('r','p','v','m','f')
              AND a.attnum > 0 AND NOT a.attisdropped
              AND (has_column_privilege('talos_observer', c.oid, a.attnum, 'INSERT,UPDATE,REFERENCES')
                OR has_table_privilege('talos_observer', c.oid, 'DELETE,TRUNCATE,TRIGGER')
                OR has_column_privilege('talos_observer', c.oid, a.attnum, 'SELECT') <>
                   (c.oid = 'public._sqlx_migrations'::regclass AND a.attname IN ('version','success','checksum'))))
    THEN
        RAISE EXCEPTION 'Unexpected observer privileges';
    END IF;
END $$;
SELECT version, success, checksum FROM public._sqlx_migrations LIMIT 0;
COMMIT;
