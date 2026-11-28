#!/usr/bin/env bash
set -euo pipefail
umask 077

local_podman() {
  podman --remote=false "$@"
}

if [[ "$(local_podman info --format '{{.Host.Security.Rootless}}')" != true ]]; then
  printf 'Run this fixture with local rootless Podman.\n' >&2
  exit 1
fi

fixture="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
scratch="$(mktemp -d)"
container=""
cleanup() {
  local status=$? failed=0
  if [[ -n "$container" ]]; then
    local_podman rm --force --volumes "$container" >/dev/null || failed=1
  fi
  rm -rf -- "$scratch" || failed=1
  if (( failed )); then
    printf 'Could not fully clean up the disposable RustFS fixture.\n' >&2
    (( status )) || status=1
  fi
  exit "$status"
}
trap cleanup EXIT

rustfs_image='docker.io/rustfs/rustfs:1.0.7@sha256:69bd3c4d8d79b74723bfd68c9fbd9085155d4d4b44a5a136d87502f3075cc68c'
admin=fixture-administrator
publisher=fixture-route-author
reader=fixture-proxy-reader
admin_secret="$(openssl rand -hex 16)"
container="$(RUSTFS_ACCESS_KEY="$admin" RUSTFS_SECRET_KEY="$admin_secret" \
  local_podman create --publish 127.0.0.1::9000 --env RUSTFS_ACCESS_KEY \
  --env RUSTFS_SECRET_KEY --env RUSTFS_CONSOLE_ENABLE=false "$rustfs_image")"
publisher_secret="$(openssl rand -hex 16)"
reader_secret="$(openssl rand -hex 16)"
local_podman start "$container" >/dev/null
endpoint="http://$(local_podman port "$container" 9000/tcp)"

run_as() {
  local key="$1" secret="$2"
  shift 2
  env -i PATH="$PATH" HOME="$scratch" NO_PROXY=127.0.0.1 \
    AWS_ACCESS_KEY_ID="$key" AWS_SECRET_ACCESS_KEY="$secret" AWS_DEFAULT_REGION=us-east-1 \
    AWS_EC2_METADATA_DISABLED=true AWS_CONFIG_FILE=/dev/null AWS_SHARED_CREDENTIALS_FILE=/dev/null \
    AWS_PAGER= TF_IN_AUTOMATION=1 TF_VAR_endpoint="$endpoint" "$@"
}

s3() {
  local key="$1" secret="$2"
  shift 2
  run_as "$key" "$secret" aws --endpoint-url "$endpoint" \
    --cli-connect-timeout 2 --cli-read-timeout 5 --no-cli-pager s3api "$@"
}

tofu_publish() {
  run_as "$publisher" "$publisher_secret" tofu -chdir="$scratch" "$@"
}

create_account() {
  local key="$1" secret="$2" resource="$3"
  shift 3
  local actions request
  actions="$(jq -cn --args '$ARGS.positional' "$@")"
  request="$scratch/account.json"
  FIXTURE_SECRET="$secret" jq -n --args \
    '$ARGS.positional as [$key, $resource, $actions, $expiration] |
      {accessKey:$key, secretKey:env.FIXTURE_SECRET, name:$key, expiration:$expiration, expiry:false,
       impliedPolicy:false, policy:({Version:"2012-10-17",
         Statement:[{Effect:"Allow", Action:($actions|fromjson), Resource:[$resource]}]}|tojson)}' \
    "$key" "$resource" "$actions" "$(date -u -d '+1 hour' +%FT%TZ)" \
    >"$request"
  printf 'user = "%s:%s"\n' "$admin" "$admin_secret" |
    curl -q --config - --noproxy '*' --silent --show-error --fail --max-time 10 \
      --aws-sigv4 'aws:amz:us-east-1:s3' \
      --request PUT --header 'Content-Type: application/json' --data-binary "@$request" \
      --output /dev/null "$endpoint/rustfs/admin/v3/add-service-accounts"
}

deny() {
  if "$@" >"$scratch/denied.log" 2>&1; then
    printf 'Expected an authorization failure, but the operation succeeded.\n' >&2
    return 1
  fi
  grep -Ei 'AccessDenied|Forbidden|status code: 403' "$scratch/denied.log" >&2
}

for ((attempt = 0; ; attempt++)); do
  if curl -q --noproxy '*' --silent --fail --max-time 2 "$endpoint/health" >/dev/null; then
    break
  fi
  if (( attempt == 44 )); then
    printf 'Disposable RustFS did not become ready.\n' >&2
    exit 1
  fi
  sleep 1
done
s3 "$admin" "$admin_secret" create-bucket --bucket fixture-routes >/dev/null
s3 "$admin" "$admin_secret" put-bucket-versioning --bucket fixture-routes --versioning-configuration Status=Enabled
create_account "$publisher" "$publisher_secret" 'arn:aws:s3:::fixture-routes/routes/example.json' \
  s3:GetObject s3:GetObjectTagging s3:PutObject
create_account "$reader" "$reader_secret" 'arn:aws:s3:::fixture-routes/routes/*' s3:GetObjectVersion

cp -- "$fixture/main.tf" "$fixture/.terraform.lock.hcl" "$scratch/"
printf '%s\n' '{"hostname":"example.test","backend":"http://origin-one.test"}' >"$scratch/route.json"
cp -- "$scratch/route.json" "$scratch/original.json"
tofu_publish init -backend=false -input=false -lockfile=readonly -no-color
tofu_publish apply -auto-approve -input=false -no-color
original="$(tofu_publish output -raw version_id)"
[[ -n "$original" && "$original" != null ]]

printf '%s\n' '{"hostname":"example.test","backend":"http://origin-two.test"}' >"$scratch/route.json"
tofu_publish apply -auto-approve -input=false -no-color
updated="$(tofu_publish output -raw version_id)"
[[ -n "$updated" && "$updated" != null && "$updated" != "$original" ]]
s3 "$reader" "$reader_secret" get-object --bucket fixture-routes --key routes/example.json \
  --version-id "$updated" "$scratch/fetched-update.json" >/dev/null
cmp -- "$scratch/route.json" "$scratch/fetched-update.json"

printf '%s\n' '{"withdrawn":true}' >"$scratch/route.json"
tofu_publish apply -auto-approve -input=false -no-color
withdrawn="$(tofu_publish output -raw version_id)"
[[ -n "$withdrawn" && "$withdrawn" != null && "$withdrawn" != "$updated" ]]
s3 "$reader" "$reader_secret" get-object --bucket fixture-routes --key routes/example.json \
  --version-id "$withdrawn" "$scratch/fetched-withdrawal.json" >/dev/null
cmp -- "$scratch/route.json" "$scratch/fetched-withdrawal.json"

deny s3 "$publisher" "$publisher_secret" put-object --bucket fixture-routes --key routes/other.json \
  --body "$scratch/route.json"
deny s3 "$reader" "$reader_secret" put-object --bucket fixture-routes --key routes/example.json \
  --body "$scratch/route.json"
deny s3 "$publisher" "$publisher_secret" delete-object --bucket fixture-routes --key routes/example.json
deny s3 "$publisher" "$publisher_secret" delete-object --bucket fixture-routes --key routes/example.json \
  --version-id "$original"
deny tofu_publish destroy -auto-approve -input=false -no-color
s3 "$reader" "$reader_secret" get-object --bucket fixture-routes --key routes/example.json \
  --version-id "$original" "$scratch/fetched-original.json" >/dev/null
cmp -- "$scratch/original.json" "$scratch/fetched-original.json"
printf 'Route publication, versioned reads, scoped access and retained history passed.\n'
