# Reverse Proxy Collector

The proxy collector forwards Nginx signals to the Observability Warehouse.
It accepts trace input on loopback and sends OTLP/HTTP to the approved
private Alloy receiver. The operator approved plaintext on this path.
Restrict it to the intended sender and destination. Do not use this
configuration over a public or untrusted network.

## Install and Start

1. On an approved Debian 13 amd64 proxy, install the matching Nginx OTel
   module from the signed Nginx repository. The VM bootstrap pins the Nginx
   and module versions together. On an existing guest, install the
   matching package and the reviewed files at their `cloud-init.tf` paths.
   Include the `logrotate` package. Do not rerun cloud-init. Run
   `systemd-sysusers /etc/sysusers.d/reverse-proxy-telemetry.conf` and
   `systemd-tmpfiles --create /etc/tmpfiles.d/reverse-proxy-telemetry.conf`
   before validating or reloading Nginx.
2. Verify the [Collector Contrib release archive] before extracting
   `otelcol-contrib`. This check expects version `0.166.0`:

   ```bash
   sha256sum -c <<'EOF'
   928cb39c115d428c53211818b7e33cd8b26810b8896dc74e0bd13b8d1457c391  otelcol-contrib_0.166.0_linux_amd64.tar.gz
   EOF
   ```

   Install the verified executable at `/usr/local/bin/otelcol-contrib`,
   root-owned with mode `0755`.
3. In the root-owned `0600` file
   `/etc/reverse-proxy/telemetry/warehouse.env`, set
   `WAREHOUSE_OTLP_AUTHORITY=<collector-host>:<otlp-http-port>` to the
   approved private collector endpoint. Do not include a scheme, path,
   credentials, or query string.
4. Run `systemctl daemon-reload` and
   `systemctl enable --now reverse-proxy-telemetry.service`. The unit
   validates its configuration as the telemetry user before it starts.
   On an existing guest with an active collector, restart the service to
   load the updated pipeline: `systemctl restart reverse-proxy-telemetry.service`.
   Check the service journal for the loopback gRPC listener before
   activating traced routes, then verify the signals at the Warehouse.
5. Enable the health sampler with
   `systemctl enable --now reverse-proxy-health.timer`. Check
   `journalctl -u reverse-proxy-health.service` if samples do not arrive.

Nginx enables tracing on generated application routes. If a route was
already active, reactivate its approved release to pick up the new route
directives. The collector does not need to be available for Nginx to serve
traffic.

## Data and Failure Behavior

The collector exports correlated traces and structured access logs.
It replaces raw log bodies and keeps only route, status, duration, and
security outcome fields. The trace and span IDs are carried as correlation
fields. Nginx writes dedicated access and error logs under
`/var/log/reverse-proxy`; their rotation preserves access for the
telemetry group. The `nginx` worker can traverse the directory to reopen
its own logs after rotation, but cannot list it. The error pipeline
exports a severity and a bounded
event class, not the original message. Review original diagnostic details
on the guest over verified SSH. Do not grant the collector access to the
raw CrowdSec acquisition log or add request paths, query strings, or
headers to Warehouse telemetry.

Nginx connection and request metrics come from its loopback status
listener. The collector derives counts and latency by route, status,
and security outcome from sanitized spans. It uses cumulative metrics
for the Warehouse and bounds the number of tracked combinations.
CrowdSec metrics include parser activity, AppSec requests and blocks,
and LAPI bouncer requests and decision responses. They do not imply
native security traces. The host metrics report CPU, memory, and load.

The health timer records a fixed set of fields once a minute: unit states,
local LAPI and AppSec listener availability, certificate time remaining,
and the last systemd results for Certbot and Hub maintenance. A listening
port does not prove authenticated decisions. A successful Certbot unit is
not proof that a new leaf was served; verify renewal from a client.
The sampler distinguishes an in-progress run from success, and reports
failures even if the main command did not start. It exports neither
journal text nor certificate contents.

For CrowdSec diagnostics, the sampler reads the engine's JSON journal and
reports warning and error counts over the preceding 65 seconds. It checks
at most 128 matching entries and reports partial or unavailable samples.
Counts are snapshots, not counters or event receipts. For existing guests,
install the reviewed CrowdSec configuration and reload the engine in an
approved window to enable JSON logging. Use the proxy access log outcomes
for per-request enforcement, and the guest journal for raw engine detail.

The exporter uses an in-memory queue with bounded retry. A prolonged
outage or collector restart can lose queued telemetry. Nginx does not wait
for export. The file receiver saves read positions in
`/var/lib/reverse-proxy-telemetry` and starts at the end of the log without
a saved position. A read position is not a receipt from the Warehouse.

[Collector Contrib release archive]: https://github.com/open-telemetry/opentelemetry-collector-releases/releases/download/v0.166.0/otelcol-contrib_0.166.0_linux_amd64.tar.gz
