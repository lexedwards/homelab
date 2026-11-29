# CrowdSec Engine and Hub

The proxy runs CrowdSec as a native service on Debian 13 amd64. LAPI,
AppSec, and Prometheus listen only on loopback. The engine does not enroll
with CrowdSec's Central API. Do not expose the local ports or enable a
private-network allowlist: private clients still need inspection.

## Install and Enroll

The upstream Debian package configures local services, starts the engine
and enables Hub maintenance in its install hook. Build the proxy's package
instead. It installs checksum-verified release binaries and supporting
files without running any setup commands.

1. On an amd64 workstation, download the [release archive] and [license].
   Keep them in a directory outside the repository as `crowdsec-release.tgz`
   and `LICENSE`. From this directory, use rootless Podman to build into a
   new empty output directory:

   ```bash
   podman --remote=false build --build-context 'upstream=<download-directory>' \
     --output 'type=local,dest=<output-directory>' .
   ```

2. Verify `SHA256SUMS` before publishing to the approved [runtime APT
   repository]. Cloud-init installs the pinned package on new guests.
   For existing guests, use APT in an approved maintenance window.

   New guests receive the engine config, acquisition config, and systemd
   units through cloud-init. On an existing guest, install the reviewed
   files from `infrastructure/config/` at their `cloud-init.tf` paths rather
   than replaying first boot. Apply the Nginx drop-in with
   `systemctl daemon-reload`. If `/var/log/nginx/crowdsec.log` already exists,
   restrict it to mode `0640` or tighter before any reload. On an active
   guest, create the new log with mode `0640` as root if it does not exist;
   a reload does not change the running Nginx master's umask. Never truncate
   an existing log during this step.

   Run a manual Nginx config test with `umask 027` or tighter. Start or
   reload Nginx and verify the log is not world-readable before starting
   CrowdSec.

3. For a new engine only, run this in a root Bash shell. Stop if a step fails:

   ```bash
   (
     set -e
     umask 077
     test ! -e /etc/crowdsec/local_api_credentials.yaml
     test ! -L /etc/crowdsec/local_api_credentials.yaml
     test ! -e /var/lib/crowdsec/data/crowdsec.db
     install -d -m 0700 /var/lib/crowdsec /var/lib/crowdsec/data /var/lib/crowdsec/hub
     cscli hub update
     cscli parsers install crowdsecurity/syslog-logs
     cscli collections install crowdsecurity/nginx \
       crowdsecurity/appsec-generic-rules crowdsecurity/appsec-virtual-patching
     cscli machines add reverse-proxy-engine --auto --url http://127.0.0.1:8080/
     crowdsec -t
     systemctl daemon-reload
     systemctl enable --now crowdsec.service
   )
   ```

   Check `systemctl is-active crowdsec.service`, `cscli lapi status`,
   and the three listeners. Check that `cscli collections list` includes
   all three enabled collections. Confirm parser activity with
   `cscli metrics` after a request from an approved test client. This
   proves the engine runs, not that Nginx enforces its decisions. Do not
   migrate production routes until the bouncer and failure handling have
   passed acceptance.

Keep `/etc/crowdsec/local_api_credentials.yaml` mode `0600`. Back up the
engine identity and `/var/lib/crowdsec` under protected custody, together
with the config and installed Hub selection. For replacement, restore
matching state and identity before starting the service. Do not issue a
new identity over an existing one or overwrite an active SQLite database.
If enrollment fails partway through, inspect the local state before retrying.

The local Nginx acquisition log uses the connection address and normalized
path, not query strings or request headers. Treat it as sensitive; do not
export it directly. Review the standard Nginx log rotation and the guest's
journald retention. CrowdSec engine and Hub output is available in the
journal.

## Maintain Hub Content

After initial acceptance, enable `crowdsec-hub-update.timer`. The timer runs
daily with up to 30 minutes of delay and catches up after downtime. The
service runs `cscli hub update`, then `cscli hub upgrade`, then a validated
engine reload. A failed step stops the sequence and is logged. The timer
does not upgrade packages.

Use `journalctl -u crowdsec-hub-update.service` and `cscli hub list` to check
the run and installed content. A native reload briefly takes the AppSec
listener offline. Check that it is ready again and confirm active enforcement
after rule changes; a successful timer run only confirms the reload was
requested. If validation fails, inspect the journal and restore compatible Hub
content before reloading or restarting. Use the independent SSH path for recovery.

[release archive]: https://github.com/crowdsecurity/crowdsec/releases/download/v1.8.2/crowdsec-release.tgz
[license]: https://raw.githubusercontent.com/crowdsecurity/crowdsec/v1.8.2/LICENSE
[runtime APT repository]: ../README.md
