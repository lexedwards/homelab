\set ON_ERROR_STOP on
\connect talos

BEGIN;
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT FROM pg_catalog.pg_class
        WHERE oid = 'public._sqlx_migrations'::regclass
          AND relowner = 'talos'::regrole AND relkind = 'r' AND NOT relrowsecurity
    ) THEN
        RAISE EXCEPTION 'Expected the Talos migration ledger';
    END IF;
END
$$;

-- Large objects do not require CREATE on a schema.
REVOKE EXECUTE ON FUNCTION pg_catalog.lo_create(oid), pg_catalog.lo_creat(integer),
    pg_catalog.lo_from_bytea(oid, bytea) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_catalog.lo_create(oid), pg_catalog.lo_creat(integer),
    pg_catalog.lo_from_bytea(oid, bytea) TO talos;

CREATE ROLE talos_observer LOGIN CONNECTION LIMIT 2 PASSWORD NULL;
ALTER ROLE talos_observer SET default_transaction_read_only = on;
ALTER ROLE talos_observer SET search_path = pg_catalog;
GRANT CONNECT ON DATABASE talos TO talos_observer;
GRANT USAGE ON SCHEMA public TO talos_observer;
GRANT SELECT (version, success, checksum) ON public._sqlx_migrations TO talos_observer;
COMMIT;
