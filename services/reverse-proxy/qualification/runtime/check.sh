#!/usr/bin/env bash
set -euo pipefail
umask 077

local_podman() {
  podman --remote=false "$@"
}

fail() {
  printf 'Runtime qualification failed: %s\n' "$*" >&2
  exit 1
}

wait_for() {
  local label="$1"
  shift
  for ((attempt = 0; attempt < 100; attempt++)); do
    if "$@" >/dev/null 2>&1; then
      return
    fi
    sleep 0.2
  done
  fail "$label"
}

fixture="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
[[ "$(local_podman info --format '{{.Host.Security.Rootless}}')" == true ]] ||
  fail 'use local rootless Podman'
[[ "$(uname -m)" == x86_64 ]] || fail 'the pinned Nginx packages require x86-64'

scratch="$(mktemp -d)"
pod=""
cleanup() {
  local status=$? failed=0
  if [[ -n "$pod" ]]; then
    if (( status != 0 )); then
      for component in "${receiver:-}" "${collector:-}" "${crowdsec:-}" "${nginx:-}"; do
        if [[ -n "$component" ]]; then
          local_podman logs --tail 12 "$component" >&2 || true
        fi
      done
    fi
    local_podman pod rm --force "$pod" >/dev/null || failed=1
  fi
  rm -rf -- "$scratch" || failed=1
  if (( failed )); then
    printf 'Could not fully clean up the disposable runtime fixture.\n' >&2
    (( status )) || status=1
  fi
  exit "$status"
}
trap cleanup EXIT

otel_image='docker.io/otel/opentelemetry-collector-contrib:0.166.0@sha256:3a457b435f530121ad979771bc23d11f7ddd2cc7be219d27db0e6c3751750118'
crowdsec_image='docker.io/crowdsecurity/crowdsec:v1.8.2@sha256:2191029f82fce28971706f146cd0cde20a5d39dc9a0ccef7dfffc503d74bc707'

if ! local_podman build --layers --iidfile "$scratch/nginx.iid" \
  --file "$fixture/Containerfile" "$fixture" >"$scratch/build.log" 2>&1; then
  tail -45 "$scratch/build.log" >&2
  fail 'unable to build the Nginx fixture'
fi
image="$(cat "$scratch/nginx.iid")"
local_podman run --rm --network none "$image" cat /etc/nginx/fixture-parser.yaml >"$scratch/nginx-logs.yaml"

mkdir "$scratch/logs"
touch "$scratch/logs/"{access.json,access.crowdsec,crowdsec.log,error.log}
head -c 32768 /dev/zero >"$scratch/upload.data"
head -c 524289 /dev/zero >"$scratch/oversize.data"
openssl req -x509 -newkey rsa:2048 -noenc -days 1 -subj /CN=proxy.test \
  -addext subjectAltName=DNS:proxy.test -keyout "$scratch/key.pem" -out "$scratch/cert.pem" 2>/dev/null

pod="$(local_podman pod create --network none --label io.homelab.fixture=proxy-runtime)"
receiver="$(local_podman run --detach --pod "$pod" --image-volume=ignore \
  --volume "$fixture/receiver.yaml:/receiver.yaml:ro" "$otel_image" --config=/receiver.yaml)"
collector="$(local_podman run --detach --pod "$pod" --image-volume=ignore --user 0 \
  --volume "$fixture/collector.yaml:/collector.yaml:ro" \
  --volume "$scratch/logs:/logs:ro" "$otel_image" --config=/collector.yaml)"
crowdsec="$(local_podman run --detach --pod "$pod" --image-volume=ignore --entrypoint /bin/bash \
  --volume "$fixture:/config:ro" --volume "$scratch:/fixture:rw" "$crowdsec_image" /config/crowdsec.sh)"
wait_for 'CrowdSec local API did not become ready' local_podman exec "$crowdsec" cscli lapi status
nginx="$(local_podman run --detach --pod "$pod" --image-volume=ignore \
  --volume "$fixture:/config:ro" --volume "$scratch:/fixture:rw" "$image" bash /config/nginx.sh)"
wait_for 'AppSec did not become ready' local_podman exec "$nginx" \
  curl -q --noproxy '*' --silent --max-time 2 --output /dev/null http://127.0.0.1:7422/

request() {
  local_podman exec "$nginx" curl -q --silent --show-error --max-time 5 --noproxy '*' \
    --cacert /fixture/cert.pem --resolve proxy.test:8443:127.0.0.1 "$@"
}

site='https://proxy.test:8443'
status() {
  request --output /dev/null --write-out '%{http_code}' "$@"
}

body="$(request --fail --http2 --compressed -D /fixture/response.headers "$site/?token=fixture-sensitive-marker")"
grep -q '^HTTP/2 200' "$scratch/response.headers" || fail 'HTTP/2 was not negotiated'
grep -qi '^content-encoding: gzip' "$scratch/response.headers" || fail 'text was not compressed'
[[ "$body" =~ ^fixture-backend\ 00-([0-9a-f]{32})-[0-9a-f]{16}-01$ ]] ||
  fail 'the backend did not receive W3C trace context'
trace="${BASH_REMATCH[1]}"
[[ "$(request --fail --http1.1 "$site/media")" == fixture-media ]] || fail 'media route failed'
[[ "$(request --fail --http1.1 --compressed --write-out '%header{content-encoding}' "$site/media")" == fixture-media ]] ||
  fail 'media was recompressed'

[[ "$(request --fail --http2 --data-binary @/fixture/upload.data "$site/upload")" == 32768 ]] ||
  fail 'buffered upload did not reach the backend intact'
[[ "$(request --fail --http2 -H 'Content-Length:' --data-binary @/fixture/upload.data "$site/upload")" == 32768 ]] ||
  fail 'upload without Content-Length did not reach the backend under the observed policy'
[[ "$(status --http2 --data-binary @/fixture/oversize.data "$site/upload")" == 413 ]] ||
  fail 'the Nginx upload limit was not enforced'

stream_first_chunk() {
  local code=0
  request --fail --no-buffer --max-time 0.8 "$site/stream" >"$scratch/stream.out" 2>/dev/null || code=$?
  [[ "$code" == 28 && "$(cat "$scratch/stream.out")" == first ]]
}
stream_first_chunk || fail 'the first streaming chunk was not delivered before the stream completed'
[[ "$(request --fail --no-buffer "$site/stream")" == $'first\nlast' ]] ||
  fail 'the complete stream was not delivered'

[[ "$(status --http2 "$site/fixture-block")" == 403 ]] || fail 'the AppSec marker was not blocked'
local_podman exec "$crowdsec" cscli decisions add --ip 127.0.0.1 --duration 1m --reason fixture-decision
is_banned() {
  [[ "$(status --http2 "$site/")" == 403 ]]
}
wait_for 'the IP decision did not take effect' is_banned
local_podman exec "$crowdsec" cscli decisions delete --ip 127.0.0.1
is_allowed() {
  [[ "$(status --http2 "$site/")" == 200 ]]
}
wait_for 'the removed IP decision was still enforced' is_allowed
parses_nginx() {
  local_podman exec "$crowdsec" cscli metrics show parsers --no-unit |
    grep -Eq '\| crowdsecurity/nginx-logs +\| +[1-9][0-9]* +\| +[1-9][0-9]* +\|'
}
wait_for 'CrowdSec did not parse Nginx access logs' parses_nginx

otlp_received() {
  local_podman logs "$receiver" >"$scratch/otlp.log" 2>&1 &&
    grep -Eq "Trace ID[[:space:]]*:[[:space:]]*$trace" "$scratch/otlp.log" &&
    grep -F 'Body: Str({"trace_id":' "$scratch/otlp.log" | grep -F "$trace" >/dev/null &&
    grep -Fq 'Name: nginx.connections_accepted' "$scratch/otlp.log" &&
    grep -Fq 'Name: traces.span.metrics.duration' "$scratch/otlp.log" &&
    grep -Fq 'Name: cs_lapi_bouncer_requests_total' "$scratch/otlp.log" &&
    grep -Fq 'Name: cs_appsec_block_total' "$scratch/otlp.log" &&
    grep -Fq 'Body: Str(appsec_block)' "$scratch/otlp.log"
}
wait_for 'expected traces, correlated logs and metrics did not reach the OTLP receiver' otlp_received

local_podman stop "$crowdsec" >/dev/null
[[ "$(status --http2 "$site/?token=fixture-sensitive-marker")" == 200 ]] ||
  fail 'the observed passthrough policy did not preserve service during the simulated outage'
grep -Fq 'fixture-sensitive-marker' "$scratch/logs/error.log" ||
  fail 'the fixture did not exercise query redaction on a real error log line'
degraded_received() {
  local_podman logs "$receiver" >"$scratch/otlp.log" 2>&1 &&
    grep -Fq 'Body: Str(appsec_unavailable)' "$scratch/otlp.log"
}
wait_for 'sanitised AppSec failure was not exported' degraded_received
if grep -Fq 'fixture-sensitive-marker' "$scratch/otlp.log"; then
  fail 'a synthetic sensitive query value reached the OTLP receiver'
fi

printf 'Runtime qualification passed: HTTPS, upload and streaming, CrowdSec enforcement, and sanitised OTLP.\n'
