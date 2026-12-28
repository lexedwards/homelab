#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
exec podman run --rm -i --network none --user postgres \
  -v "$PWD:/runtime:ro" -w /runtime docker.io/library/postgres:19 bash -eu <<'TEST'
export PGHOST=/tmp PGUSER=postgres
initdb -D /tmp/cluster -A trust >/dev/null
pg_ctl -D /tmp/cluster -l /tmp/server.log -o "-k /tmp -h ''" start
sql=(psql -Xwq -v ON_ERROR_STOP=1)
"${sql[@]}" -d postgres <<'SQL'
CREATE ROLE operator_fixture LOGIN CREATEROLE CREATEDB CONNECTION LIMIT 4;
CREATE ROLE alloy LOGIN CONNECTION LIMIT 2;
GRANT pg_monitor TO operator_fixture;
REVOKE CONNECT ON DATABASE postgres, template1 FROM PUBLIC;
REVOKE TEMPORARY ON DATABASE template1 FROM PUBLIC;
GRANT CONNECT ON DATABASE postgres TO operator_fixture;
SET ROLE operator_fixture;
CREATE ROLE n8n LOGIN CONNECTION LIMIT 20;
CREATE ROLE openbao_n8n LOGIN CREATEROLE CONNECTION LIMIT 4;
GRANT n8n, openbao_n8n TO operator_fixture WITH INHERIT FALSE, SET TRUE;
GRANT n8n TO openbao_n8n WITH ADMIN TRUE, INHERIT FALSE, SET FALSE;
CREATE DATABASE n8n OWNER n8n;
RESET ROLE;
GRANT CONNECT ON DATABASE postgres TO openbao_n8n;
REVOKE ALL ON DATABASE n8n FROM PUBLIC;
\connect n8n
SET ROLE n8n;
CREATE TABLE retained AS SELECT 42 AS value;
SQL
check=("${sql[@]}" -d n8n -v operator=operator_fixture -f adopt-n8n.sql)
"${check[@]}"
"${check[@]}"
"${sql[@]}" -d n8n -c 'SELECT 1/(value-41) FROM retained'
reject() {
  if "${check[@]}"; then exit 1; fi
}
"${sql[@]}" -d n8n -c 'GRANT CREATE ON SCHEMA public TO PUBLIC'
reject
"${sql[@]}" -d n8n -c 'REVOKE CREATE ON SCHEMA public FROM PUBLIC; GRANT CONNECT ON DATABASE n8n TO openbao_n8n'
reject
"${sql[@]}" -d n8n -c 'REVOKE CONNECT ON DATABASE n8n FROM openbao_n8n; GRANT pg_write_all_data TO operator_fixture'
reject
"${sql[@]}" -d n8n -c 'REVOKE pg_write_all_data FROM operator_fixture'
"${sql[@]}" -d n8n -c 'GRANT pg_write_all_data TO pg_monitor'
reject
"${sql[@]}" -d n8n -c 'REVOKE pg_write_all_data FROM pg_monitor; GRANT CREATE ON DATABASE postgres TO openbao_n8n'
reject
"${sql[@]}" -d n8n -c 'REVOKE CREATE ON DATABASE postgres FROM openbao_n8n'
"${sql[@]}" -d n8n -c 'GRANT SELECT (value) ON retained TO PUBLIC'
reject
"${sql[@]}" -d n8n -c 'REVOKE SELECT (value) ON retained FROM PUBLIC'
"${sql[@]}" -d n8n -c 'SET ROLE operator_fixture; GRANT n8n TO openbao_n8n WITH SET TRUE'
reject
"${sql[@]}" -d n8n -c 'SET ROLE operator_fixture; GRANT n8n TO openbao_n8n WITH SET FALSE'
"${check[@]}"
TEST
