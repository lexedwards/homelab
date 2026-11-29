#!/usr/bin/env bash
set -euo pipefail
umask 077

lineage=/etc/letsencrypt/live/postgresql
[[ "${RENEWED_LINEAGE:-}" == "$lineage" ]] || exit 0

tls=/etc/postgresql-tls
current=$tls/current
ca=/etc/ssl/certs/ca-certificates.crt
exec 9>/run/lock/postgresql-tls.lock
flock -x 9

fail() {
  printf 'PostgreSQL certificate: %s\n' "$*" >&2
  exit 1
}

IFS= read -r domain <"$tls/domain"
label='[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?'
[[ "$domain" =~ ^($label\.)+$label$ && ${#domain} -le 253 ]] || fail 'expected one approved DNS name'
sans="$(openssl x509 -in "$lineage/cert.pem" -noout -ext subjectAltName |
  sed '1d' | tr -d '[:space:]')"
[[ "$sans" == "DNS:$domain" ]] || fail 'certificate SAN does not match the approved name'
openssl verify -CAfile "$ca" -no-CApath -no-CAstore -purpose sslserver \
  -verify_hostname "$domain" -untrusted "$lineage/chain.pem" "$lineage/cert.pem" >/dev/null
cert_key="$(openssl x509 -in "$lineage/cert.pem" -noout -pubkey)"
private_key_public="$(openssl pkey -in "$lineage/privkey.pem" -passin pass: -pubout)"
[[ "$cert_key" == "$private_key_public" ]] || fail 'certificate and key do not match'

mapfile -t clusters < <(pg_lsclusters --no-header)
(( ${#clusters[@]} == 1 )) || fail 'expected exactly one PostgreSQL cluster'
read -r version cluster port _ <<<"${clusters[0]}"
[[ "$version" =~ ^[0-9]+$ && "$cluster" =~ ^[a-z0-9_]+$ && "$port" =~ ^[0-9]+$ ]] ||
  fail 'unexpected cluster listing'
unit="postgresql@$version-$cluster.service"

previous=""
if [[ -L "$current" ]]; then
  previous="$(readlink -- "$current")"
  [[ "$previous" =~ ^cert\.[a-zA-Z0-9]+$ && -d "$tls/$previous" ]] ||
    fail 'current certificate link has an unexpected target'
elif [[ -e "$current" ]]; then
  fail 'current certificate path is not a managed link'
fi

active=false
if systemctl is-active --quiet "$unit"; then
  active=true
  [[ -n "$previous" ]] || fail 'active PostgreSQL has no previous managed certificate'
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
        systemctl reload "$unit" || printf 'Could not reload the previous certificate.\n' >&2
      fi
      selected="$previous"
    else
      printf 'Could not restore the previous certificate link; operator intervention required.\n' >&2
    fi
  fi
  if ! $committed && [[ "$selected" != "$generation_id" ]]; then
    rm -f -- "$generation/"{fullchain.pem,privkey.pem,selection}
    rmdir -- "$generation"
  fi
  exit "$status"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

cat -- "$lineage/cert.pem" "$lineage/chain.pem" >"$generation/fullchain.pem"
install -m 0640 -g postgres -- "$lineage/privkey.pem" "$generation/privkey.pem"
chmod 0644 -- "$generation/fullchain.pem"
chgrp postgres -- "$generation"
chmod 0750 -- "$generation"

select_generation "$generation_id"
if $active; then
  systemctl reload "$unit"
  expected="$(openssl x509 -in "$generation/fullchain.pem" -noout -sha256 -fingerprint)"
  for ((attempt = 0; attempt < 8; attempt++)); do
    if served="$(timeout 2s openssl s_client -starttls postgres -connect "127.0.0.1:$port" \
      -servername "$domain" -verify_hostname "$domain" -verify_return_error -CAfile "$ca" \
      </dev/null 2>/dev/null | openssl x509 -noout -sha256 -fingerprint 2>/dev/null)" &&
      [[ "$served" == "$expected" ]]; then
      committed=true
      exit 0
    fi
    sleep 0.25
  done
  fail 'the expected certificate was not served after reload'
fi
committed=true
