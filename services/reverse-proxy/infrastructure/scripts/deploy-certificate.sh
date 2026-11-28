#!/usr/bin/env bash
set -euo pipefail
umask 077

lineage=/etc/letsencrypt/live/reverse-proxy
[[ "${RENEWED_LINEAGE:-}" == "$lineage" ]] || exit 0

base=/etc/reverse-proxy
tls=$base/tls
current=$tls/current
ca=/etc/ssl/certs/ca-certificates.crt
exec 9>/run/lock/reverse-proxy-config.lock
flock -x 9

fail() {
  printf 'Reverse proxy certificate: %s\n' "$*" >&2
  exit 1
}

IFS= read -r wildcard <"$tls/wildcard"
label='[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?'
[[ "$wildcard" =~ ^\*\.($label\.)+$label$ ]] || fail 'expected one approved DNS wildcard'
probe="reverse-proxy-health.${wildcard:2}"
(( ${#probe} <= 253 )) || fail 'wildcard is too long'
sans="$(openssl x509 -in "$lineage/cert.pem" -noout -ext subjectAltName |
  sed '1d' | tr -d '[:space:]')"
[[ "$sans" == "DNS:$wildcard" ]] || fail 'certificate SAN does not match the approved wildcard'
openssl verify -CAfile "$ca" -no-CApath -no-CAstore -purpose sslserver \
  -verify_hostname "$probe" -untrusted "$lineage/chain.pem" "$lineage/cert.pem" >/dev/null
cert_key="$(openssl x509 -in "$lineage/cert.pem" -noout -pubkey)"
private_key_public="$(openssl pkey -in "$lineage/privkey.pem" -passin pass: -pubout)"
[[ "$cert_key" == "$private_key_public" ]] || fail 'certificate and key do not match'

previous=""
if [[ -L "$current" ]]; then
  previous="$(readlink -- "$current")"
  [[ "$previous" =~ ^cert\.[a-zA-Z0-9]+$ && -d "$tls/$previous" ]] ||
    fail 'current certificate link has an unexpected target'
elif [[ -e "$current" ]]; then
  fail 'current certificate path is not a managed link'
fi

active=false
if systemctl is-active --quiet nginx.service; then
  active=true
  [[ -n "$previous" ]] || fail 'active Nginx has no previous managed certificate'
fi

generation="$(mktemp -d "$tls/cert.XXXXXXXX")"
generation_id="${generation##*/}"
committed=false

select_generation() {
  if [[ -n "$1" ]]; then
    ln -s -- "$1" "$generation/selection" &&
      mv -Tf -- "$generation/selection" "$current"
  else
    rm -f -- "$current"
  fi
}

cleanup() {
  local status=$? selected
  selected="$(readlink -- "$current" || true)"
  if ! $committed && [[ "$selected" == "$generation_id" ]]; then
    if select_generation "$previous"; then
      if $active; then
        systemctl reload nginx.service || printf 'Could not reload the previous certificate.\n' >&2
      fi
      selected="$previous"
    else
      printf 'Could not restore the previous certificate link; operator intervention required.\n' >&2
    fi
  fi
  if ! $committed && [[ "$selected" != "$generation_id" ]]; then
    rm -f -- "$generation/"{fullchain.pem,privkey.pem,nginx.conf,nginx-check.conf,selection}
    rmdir -- "$generation"
  fi
  exit "$status"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

cat -- "$lineage/cert.pem" "$lineage/chain.pem" >"$generation/fullchain.pem"
install -m 0600 -- "$lineage/privkey.pem" "$generation/privkey.pem"
cat >"$generation/nginx.conf" <<EOF
ssl_certificate $generation/fullchain.pem;
ssl_certificate_key $generation/privkey.pem;

server {
    listen 443 ssl;
    http2 on;
    server_name $probe;
    access_log off;
    location = / { return 204; }
    location / { return 404; }
}
EOF

include_path="$current/nginx.conf"
grep -Fq "include $include_path;" "$base/nginx.conf" || fail 'cannot locate the managed TLS include'
sed "s|$include_path|$generation/nginx.conf|" "$base/nginx.conf" >"$generation/nginx-check.conf"
nginx -t -q -c "$generation/nginx-check.conf"
rm -f -- "$generation/nginx-check.conf"

select_generation "$generation_id"
if $active; then
  systemctl reload nginx.service
  expected="$(openssl x509 -in "$generation/fullchain.pem" -noout -sha256 -fingerprint)"
  for ((attempt = 0; attempt < 8; attempt++)); do
    if served="$(timeout 2s openssl s_client -connect 127.0.0.1:443 -servername "$probe" \
      -verify_hostname "$probe" -verify_return_error -CAfile "$ca" </dev/null 2>/dev/null |
      openssl x509 -noout -sha256 -fingerprint 2>/dev/null)" && [[ "$served" == "$expected" ]]; then
      committed=true
      exit 0
    fi
    sleep 0.25
  done
  fail 'the expected certificate was not served after reload'
fi
committed=true
