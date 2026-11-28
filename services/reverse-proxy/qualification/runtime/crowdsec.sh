#!/usr/bin/env bash
set -euo pipefail
umask 077

mkdir -p /etc/crowdsec /var/lib/crowdsec/data
cp -a /staging/etc/crowdsec/. /etc/crowdsec/
cp -a /staging/var/lib/crowdsec/data/. /var/lib/crowdsec/data/
yq -i 'del(.api.server.online_client) |
  .api.server.listen_uri = "127.0.0.1:8080" |
  .prometheus.listen_addr = "127.0.0.1"' /etc/crowdsec/config.yaml
mkdir -p /etc/crowdsec/appsec-configs /etc/crowdsec/appsec-rules
cp /config/appsec-config.yaml /etc/crowdsec/appsec-configs/fixture.yaml
cp /config/appsec-rule.yaml /etc/crowdsec/appsec-rules/fixture.yaml
cp /fixture/nginx-logs.yaml /etc/crowdsec/parsers/s01-parse/nginx-logs.yaml
cp /config/acquis.yaml /etc/crowdsec/acquis.yaml
rm /etc/crowdsec/parsers/s02-enrich/whitelists.yaml
cscli machines add fixture-engine --auto --url http://127.0.0.1:8080 --force
cscli bouncers add fixture-proxy -o raw >/fixture/bouncer-key
crowdsec -t
exec crowdsec >>/fixture/logs/crowdsec.log 2>&1
