BEGIN;

SELECT 'CREATE ROLE alloy LOGIN CONNECTION LIMIT 2'
WHERE NOT EXISTS (SELECT FROM pg_catalog.pg_roles WHERE rolname = 'alloy')
\gexec

GRANT pg_read_all_stats TO alloy;
GRANT EXECUTE ON FUNCTION pg_catalog.pg_ls_waldir() TO alloy;

COMMIT;
