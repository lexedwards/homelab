#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
rules=$(mktemp -d)
trap 'rm -rf "$rules"' EXIT
chmod 755 "$rules"
access=(python3 access.py --operator existing_monitor --operator-source 127.0.0.1/32
  --plugin-source 127.0.0.1/32 --network 127.0.0.0/8 --n8n 127.0.0.1/32)
"${access[@]}" >"$rules/base"
"${access[@]}" --talos 127.0.0.1/32 --observer 127.0.0.1/32 >"$rules/full"
if "${access[@]}" --talos 0.0.0.0/0; then exit 1; fi
podman run --rm -i --network none --user postgres -v "$rules:/rules:ro" \
  -v "$PWD:/runtime:ro" -w /runtime docker.io/library/postgres:19 bash -eu <<'TEST'
export PGHOST=/tmp PGDATABASE=postgres PGUSER=postgres
unset PGHOSTADDR PGSERVICE PGPASSWORD
initdb -D /tmp/cluster -A trust >/dev/null
cd /tmp/cluster
openssl req -new -x509 -nodes -subj /CN=localhost -addext subjectAltName=IP:127.0.0.1 \
  -keyout server.key -out server.crt 2>/dev/null
chmod 600 server.key
echo 'ssl=on' >>postgresql.conf
cd /runtime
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
"${sql[@]}" -d talos -c 'SET ROLE talos; CREATE TABLE _sqlx_migrations(version bigint, success boolean, checksum bytea, extra text)'
"${sql[@]}" -f observer.sql -f observer.sql
"${sql[@]}" -v app=talos -f service.sql
"${sql[@]}" -c 'SET SESSION AUTHORIZATION openbao_n8n; SET ROLE talos' && exit 1
export PGSSLROOTCERT=/tmp/cluster/server.crt PGSSLMODE=verify-full
rotate() {
  local pass
  pass=$(openssl rand -hex 20)
  printf '%s\n%s\n' "$pass" "$pass" | "${sql[@]}" \
    -c "SET SESSION AUTHORIZATION ${2:-postgres}" -c "\\password $1" 2>/dev/null
  export PGPASSWORD=$pass
}
reload() {
  cp "$1" /tmp/cluster/pg_hba.conf
  "${sql[@]}" -c 'SELECT 1/(count(*)=0)::int FROM pg_hba_file_rules WHERE error IS NOT NULL'
  pg_ctl -D /tmp/cluster reload
  for i in {1..50}; do
    if "${sql[@]}" -h 127.0.0.1 -U n8n -d n8n -c 'SELECT value FROM retained'; then return; fi
    sleep .1
  done
  exit 1
}
rotate n8n openbao_n8n
reload /rules/base
reload /rules/full
"${sql[@]}" -h 127.0.0.1 -U n8n -d talos -c 'SELECT 1' && exit 1
PGSSLMODE=disable "${sql[@]}" -h 127.0.0.1 -U n8n -d n8n -c 'SELECT 1' && exit 1
old=$PGPASSWORD
rotate n8n openbao_n8n
PGPASSWORD=$old "${sql[@]}" -h 127.0.0.1 -U n8n -d n8n -c 'SELECT 1' && exit 1
current=$PGPASSWORD
rotate existing_monitor
"${sql[@]}" -h 127.0.0.1 -U existing_monitor -c 'SELECT count(*) FROM pg_stat_activity'
rotate talos openbao_talos
"${sql[@]}" -h 127.0.0.1 -U talos -d talos -c 'SELECT 1'
"${sql[@]}" -h 127.0.0.1 -U talos -d n8n -c 'SELECT 1' && exit 1
rotate talos_observer
observer=$PGPASSWORD
"${sql[@]}" -h 127.0.0.1 -U talos_observer -d talos -c 'SELECT version FROM public._sqlx_migrations'
"${sql[@]}" -h 127.0.0.1 -U talos_observer -d talos -c 'SELECT extra FROM public._sqlx_migrations' && exit 1
export PGPASSWORD=$current
reload /rules/base
PGPASSWORD=$observer "${sql[@]}" -h 127.0.0.1 -U talos_observer -d talos -c 'SELECT 1' && exit 1
"${sql[@]}" -c 'ALTER ROLE n8n CREATEDB'
if "${sql[@]}" -v app=n8n -f service.sql; then exit 1; fi
TEST
