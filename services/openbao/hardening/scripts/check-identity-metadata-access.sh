#!/usr/bin/env bash
set -euo pipefail
umask 077

if [[ ${1:-} != --inside ]]; then
  : "${BAO_BINARY:?Set BAO_BINARY to a reviewed local OpenBao server binary}"
  root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
  work=$(mktemp -d)
  trap 'rm -rf -- "$work"' EXIT
  for scope in default exact; do
    paths='[]'
    if [[ $scope == exact ]]; then paths='["kv/metadata/kubernetes/test-cluster/identity"]'; fi
    printf '%s\n' 'jsonencode(nonsensitive(local.administrator_policy))' | \
      tofu -chdir="$root" console -state="$work/console.tfstate" \
      -var='openbao_address=https://localhost:18200' -var="identity_metadata_paths=$paths" | \
      jq -erj fromjson > "$work/$scope.hcl"
  done
  cmp "$root/administrator.hcl" "$work/default.hcl"
  printf '%s\n' 'jsonencode(nonsensitive(local.database_policy))' | \
    tofu -chdir="$root" console -state="$work/console.tfstate" \
    -var='openbao_address=https://localhost:18200' \
    -var='database_enrollment={service="receiver",host="localhost"}' | \
    jq -erj fromjson > "$work/enroll.hcl"
  install -m 755 "$BAO_BINARY" "$work/bao"
  install -m 755 "${BASH_SOURCE[0]}" "$work/check-identity-metadata-access.sh"
  sandbox=(bwrap)
  if [[ ${1:-} == --hosted-runner ]]; then
    sandbox=(sudo -n /usr/bin/bwrap)
    chmod 644 "$work"/*.hcl
    chmod 755 "$work"
  fi
  "${sandbox[@]}" --unshare-all --uid 0 --gid 0 --clearenv --ro-bind /usr /usr \
    --symlink usr/bin /bin --symlink usr/lib /lib --symlink usr/lib64 /lib64 \
    --ro-bind /etc/hosts /etc/hosts --proc /proc --dev /dev --tmpfs /tmp \
    --dir /tmp/fixture --ro-bind "$work" /tmp/input \
    --chdir /tmp/fixture \
    --setenv PATH /tmp/input:/usr/bin --setenv HOME /tmp/fixture \
    /usr/bin/bash /tmp/input/check-identity-metadata-access.sh --inside
  exit
fi

export BAO_ADDR=https://localhost:18200 BAO_TOKEN=synthetic-root
bao server -dev -dev-tls -dev-tls-cert-dir=/tmp/fixture -dev-root-token-id=synthetic-root \
  -dev-listen-address=127.0.0.1:18200 > /tmp/fixture/server.log 2>&1 &
server=$!
trap 'kill "$server"; wait "$server" || true' EXIT
for attempt in $(seq 1 100); do
  for certificate in /tmp/fixture/*-ca.pem; do
    if [[ -f $certificate ]]; then export BAO_CACERT="$certificate"; fi
  done
  if bao status >/dev/null 2>&1; then break; fi
  sleep 0.1
done
bao status >/dev/null
bao secrets enable -path=kv -version=2 kv > /tmp/fixture/mount-result
bao kv put kv/kubernetes/other-cluster/identity uid=synthetic > /tmp/fixture/seed-result
bao policy write fixture-administrator /tmp/input/default.hcl > /tmp/fixture/policy-result
operator=$(bao token create -policy=fixture-administrator -no-default-policy -field=token)
bao secrets enable database >/dev/null
bao write database/config/fixture plugin_name=postgresql-database-plugin \
  connection_url='postgresql://{{username}}:{{password}}@localhost:5432/postgres' \
  username=fixture password=synthetic verify_connection=false allowed_roles=fixture >/dev/null
BAO_TOKEN="$operator" bao list -format=json database/config | jq -e '. == ["fixture"]' >/dev/null
for collection in config roles static-roles; do
  [[ $(bao token capabilities "$operator" "database/$collection/") == list ]]
  [[ $(bao token capabilities "$operator" "database/$collection/fixture") == deny ]]
done
for endpoint in creds static-creds rotate-role rotate-root reset; do
  [[ $(bao token capabilities "$operator" "database/$endpoint/fixture") == deny ]]
done
echo 'Database inventory is list-only; connection details, role definitions, credentials and rotation remain denied.'
bao policy write fixture-enroll /tmp/input/enroll.hcl >/dev/null
child=$(BAO_TOKEN="$operator" bao token create -policy=fixture-enroll -no-default-policy \
  -ttl=900s -explicit-max-ttl=900s -renewable=false -field=token)
BAO_TOKEN="$child" bao token lookup -format=json | jq -e '
  .data.policies == ["fixture-enroll"] and .data.renewable == false and
  .data.orphan == false and .data.explicit_max_ttl == 900 and .data.ttl <= 900' >/dev/null
for path in config/fixture static-roles/fixture roles/receiver creds/receiver static-creds/receiver \
  rotate-root/fixture rotate-role/fixture reset/receiver; do
  [[ $(bao token capabilities "$child" "database/$path") == deny ]]
done
for path in rotate-role rotate-root; do
  [[ $(bao token capabilities "$child" "database/$path/receiver") == update ]]
done
check_write() {
  local expected=$1 path=$2
  shift 2
  if BAO_TOKEN="$child" bao write "database/$path/receiver" "$@" > /tmp/fixture/result 2>&1; then
    echo "Unexpected database write success" >&2
    exit 1
  fi
  grep -Fq "$expected" /tmp/fixture/result || { cat /tmp/fixture/result >&2; exit 1; }
}
connection=(plugin_name=postgresql-database-plugin username=openbao_receiver password=synthetic
  password_authentication=scram-sha-256 allowed_roles=receiver
  'connection_url=postgresql://{{username}}:{{password}}@localhost:5432/postgres?sslmode=verify-full')
check_write 'connection refused' config "${connection[@]}"
check_write 'Code: 403' config "${connection[@]}" verify_connection=false
check_write 'Code: 403' config "${connection[@]/allowed_roles=receiver/allowed_roles=fixture}"
check_write 'Code: 403' config "${connection[@]:0:5}" connection_url=postgresql://localhost/postgres
bao write database/config/receiver "${connection[@]}" verify_connection=false >/dev/null
role=(db_name=receiver username=receiver rotation_period=24h)
check_write 'connection refused' static-roles "${role[@]}"
check_write 'Code: 403' static-roles "${role[@]/db_name=receiver/db_name=fixture}"
check_write 'Code: 403' static-roles "${role[@]/username=receiver/username=fixture}"
check_write 'Code: 403' static-roles "${role[@]}" rotation_statements=unexpected
BAO_TOKEN="$child" bao token revoke -self >/dev/null
echo 'Isolated enrollment token verified; cross-service changes and credential access denied.'
deny() {
  if BAO_TOKEN="$operator" bao "$@" > /tmp/fixture/denied-result 2>&1; then
    printf '%s\n' 'Expected metadata/value denial was not enforced.' >&2
    exit 1
  fi
}
deny read kv/metadata/kubernetes/test-cluster/identity
deny write kv/metadata/kubernetes/test-cluster/identity cas_required=true
bao policy write fixture-administrator /tmp/input/exact.hcl > /tmp/fixture/policy-result
BAO_TOKEN="$operator" bao write kv/metadata/kubernetes/test-cluster/identity cas_required=true > /tmp/fixture/write-result
BAO_TOKEN="$operator" bao read -format=json kv/metadata/kubernetes/test-cluster/identity | \
  jq -e '.data.cas_required == true and .data.current_version == 0' >/dev/null
bao kv put -cas=0 kv/kubernetes/test-cluster/identity uid=synthetic > /tmp/fixture/identity-value-result
BAO_TOKEN="$operator" bao write kv/metadata/kubernetes/test-cluster/identity cas_required=true > /tmp/fixture/update-result
deny delete kv/metadata/kubernetes/test-cluster/identity
deny read kv/metadata/kubernetes/other-cluster/identity
deny write kv/metadata/kubernetes/other-cluster/identity cas_required=true
deny read kv/data/kubernetes/test-cluster/identity
deny write kv/data/kubernetes/test-cluster/identity uid=different
bao policy write fixture-administrator /tmp/input/default.hcl > /tmp/fixture/policy-result
deny read kv/metadata/kubernetes/test-cluster/identity
printf '%s\n' 'Exact metadata grant passed over local TLS: default/grant-removal denial, permitted missing-record creation/read/update, denied deletion, other-record and secret-value access. No production credentials or API used.'
