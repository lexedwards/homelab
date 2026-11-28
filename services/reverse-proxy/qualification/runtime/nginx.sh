#!/usr/bin/env bash
set -euo pipefail
umask 077

bouncer=/etc/crowdsec/bouncers/crowdsec-nginx-bouncer.conf
grep -Eqx '[a-zA-Z0-9]{16,}' /fixture/bouncer-key
sed -e 's|${CROWDSEC_LAPI_URL}|http://127.0.0.1:8080|' \
    -e 's|^APPSEC_URL=$|APPSEC_URL=http://127.0.0.1:7422/|' \
    /etc/nginx/bouncer-example.conf |
  awk 'BEGIN { getline key < "/fixture/bouncer-key" } { sub(/\$\{API_KEY\}/, key); print }' >"$bouncer"
nginx -t -c /config/nginx.conf
exec nginx -c /config/nginx.conf
