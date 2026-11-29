#!/usr/bin/env bash
set +x
set -Eeuo pipefail
umask 077
trap 'printf "Reverse proxy enrollment failed. Verify SSH and OpenBao access before retrying.\n" >&2' ERR

[[ $PROXY_SSH_TARGET =~ ^[a-z_][a-z0-9_-]*@[A-Za-z0-9.-]+$ ]]
[[ -f $PROXY_KNOWN_HOSTS && ! -L $PROXY_KNOWN_HOSTS ]]
[[ $(stat -c %u -- "$PROXY_KNOWN_HOSTS") == "$EUID" ]]
(( (8#$(stat -c %a -- "$PROXY_KNOWN_HOSTS") & 022) == 0 ))
[[ $PROXY_PIN_SHA256 =~ ^[a-f0-9]{64}$ ]]
[[ $BAO_ADDR =~ ^https://[A-Za-z0-9.-]+(:[0-9]{1,5})?$ && $BAO_AUTH_MOUNT =~ ^[a-z][a-z0-9-]*$ ]]
issuer=${BAO_TOKEN:-}
unset BAO_TOKEN
config=$PROXY_READER
unset PROXY_READER
work=$(mktemp -d)
trap 'rm -f -- "$work/known_hosts" "$work/header" "$work/response"; rmdir -- "$work"' EXIT
cp -- "$PROXY_KNOWN_HOSTS" "$work/known_hosts"
printf '%s  %s\n' "$PROXY_PIN_SHA256" "$work/known_hosts" | sha256sum --check --status

remote() {
  local limit=$1
  shift
  timeout "$limit" ssh -F /dev/null -T -o BatchMode=yes -o StrictHostKeyChecking=yes \
    -o "UserKnownHostsFile=$work/known_hosts" -o GlobalKnownHostsFile=/dev/null \
    -o ForwardAgent=no -o ConnectTimeout=10 -o ConnectionAttempts=1 \
    -o ServerAliveInterval=15 -o ServerAliveCountMax=2 -- "$PROXY_SSH_TARGET" "$@"
}

remote 600 'sudo -n cloud-init status --wait' </dev/null
printf '%s\n' "$config" | remote 30 'sudo -n reverse-proxy-reader configure'
status=0
remote 30 'sudo -n reverse-proxy-reader check' </dev/null || status=$?
if (( status == 0 )); then exit 0; fi
[[ $status == 10 && $issuer =~ ^[A-Za-z0-9._-]{16,2048}$ ]]

printf 'X-Vault-Token: %s\n' "$issuer" >"$work/header"
unset issuer
path="auth/$BAO_AUTH_MOUNT/role/reverse-proxy-routes/secret-id"
curl -q --fail --silent --proto '=https' --noproxy '*' \
  --connect-timeout 5 --max-time 20 --max-filesize 65536 \
  --header "@$work/header" --header 'X-Vault-Wrap-TTL: 120s' \
  --header 'Content-Type: application/json' --data '{}' \
  --output "$work/response" "$BAO_ADDR/v1/$path"
jq -er --arg path "$path" '
  .wrap_info | select(.creation_path == $path and .ttl >= 60 and .ttl <= 300)
  | .token | select(type == "string" and test("^[A-Za-z0-9._-]{16,2048}$"))
' "$work/response" | remote 45 'sudo -n reverse-proxy-reader enroll'
