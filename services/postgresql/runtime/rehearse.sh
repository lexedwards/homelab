#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
exec podman run --rm -i --network none --user postgres \
  -v "$PWD:/runtime:ro" -w /runtime docker.io/library/postgres:19 bash -eu <<'TEST'
export PGHOST=/tmp PGDATABASE=postgres PGUSER=postgres
unset PGHOSTADDR PGSERVICE PGPASSWORD
initdb -D /tmp/cluster -A trust >/dev/null
pg_ctl -D /tmp/cluster -l /tmp/server.log -o "-k /tmp" start
sql=(psql -Xwq -v ON_ERROR_STOP=1 -v create_missing=false)
"${sql[@]}" -v operator=existing_monitor -v fresh=false -f operator.sql && exit 1
"${sql[@]}" -v operator=existing_monitor -v fresh=true -f operator.sql
"${sql[@]}" -v operator=existing_monitor -v fresh=false -f operator.sql
"${sql[@]}" -c 'GRANT pg_write_all_data TO existing_monitor'
"${sql[@]}" -v operator=existing_monitor -v fresh=false -f operator.sql && exit 1
"${sql[@]}" -c 'REVOKE pg_write_all_data FROM existing_monitor'
"${sql[@]}" -f telemetry.sql -f telemetry.sql
"${sql[@]}" -U alloy -c 'SELECT count(*) FROM pg_ls_waldir()'
"${sql[@]}" -v app=n8n -f service.sql && exit 1
"${sql[@]}" -v app=n8n -v create_missing=true -f service.sql
"${sql[@]}" -d n8n -c 'SET ROLE n8n; CREATE TABLE retained AS SELECT 42 AS value'
"${sql[@]}" -v app=n8n -f service.sql
"${sql[@]}" -d n8n -c 'SELECT 1/(value-41) FROM retained'
"${sql[@]}" -d n8n -c 'REVOKE CREATE ON SCHEMA public FROM n8n'
"${sql[@]}" -v app=n8n -f service.sql && exit 1
"${sql[@]}" -d n8n -c 'GRANT CREATE ON SCHEMA public TO n8n'
"${sql[@]}" -v app=talos -v create_missing=true -f service.sql
"${sql[@]}" -v app=talos -f service.sql
"${sql[@]}" -c 'SET SESSION AUTHORIZATION openbao_n8n; SET ROLE talos' && exit 1
"${sql[@]}" -c 'ALTER ROLE n8n CREATEDB'
if "${sql[@]}" -v app=n8n -f service.sql; then exit 1; fi
TEST
