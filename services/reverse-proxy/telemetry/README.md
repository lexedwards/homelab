# Reverse Proxy Collector

The proxy collector forwards Nginx signals to the Observability Warehouse.
It accepts trace input on loopback and sends OTLP/HTTP to the approved
private Alloy receiver. The operator approved plaintext on this path.
Restrict it to the intended sender and destination. Do not use this
configuration over a public or untrusted network.

## Startup and Readiness

Cloud-init installs the pinned collector and Nginx OTel module from signed
APT repositories. It writes the approved `warehouse_otlp_authority` input
to `warehouse.env`. It installs the managed `otelcol-contrib.service` under
the same name as the package unit, so the package cannot start its stock
collector configuration. The managed unit waits for the log setup and
validates its configuration as the telemetry user before it starts.

Check `journalctl -u otelcol-contrib.service` for the loopback gRPC listener
before activating traced routes, then verify receipt at the Warehouse.
Cloud-init also enables `reverse-proxy-health.timer`; check
`journalctl -u reverse-proxy-health.service` if samples do not arrive.

### Migrate an Existing Collector

Use an approved maintenance window. Do not replay cloud-init. The package
starts `otelcol-contrib.service` during installation, so prepare the
managed unit before running APT.

1. If `reverse-proxy-telemetry.service` exists, record its active and
   enabled states with `systemctl is-active` and `systemctl is-enabled`
   before stopping and disabling it. Keep its unit and executable for
   rollback. With the collector stopped, back up its configuration,
   `/usr/local/lib/reverse-proxy/health.py`, and
   `/var/lib/reverse-proxy-telemetry`, preserving ownership and permissions.
   Nginx continues serving.
2. Install the reviewed `/etc/systemd/system/otelcol-contrib.service`,
   collector configuration, `warehouse.env`, and `health.py` at their
   cloud-init paths. The updated sampler checks the new unit name.
   Apply the telemetry sysusers and tmpfiles rules. Run
   `systemctl daemon-reload` and confirm
   `systemctl cat otelcol-contrib.service` shows the managed unit.
3. Install the pinned package with APT. Check that only
   `otelcol-contrib.service` is active, it uses the existing state
   directory, and a fresh health sample reports the collector as `active`.
   Verify fresh signals reach the Warehouse.

If the new unit fails, stop and disable it, then remove the collector
package through APT before starting the old unit. Keep the managed unit
in place during removal. With both collectors stopped, restore the prior
configuration and `health.py` and, if needed, the backup state. Run
`systemctl daemon-reload`. Restore the old unit's recorded boot enablement
and runtime state separately: enable it if it was enabled and start it
if it was active. If it was running before migration, verify that the
restored sampler reports it as `active` and fresh signals arrive again.
Never run both collectors against the same state.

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
