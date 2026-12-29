# PostgreSQL

A private, shared PostgreSQL server for homelab applications. It runs as one
Debian 13 VM with PostgreSQL 19 and pgBackRest from the PostgreSQL project's APT
repository (PGDG).
Each application gets its own login role and database. n8n is the first
consumer. `infrastructure/` owns the VM, its first-boot configuration, and its
private A record in Technitium. Alloy on the VM sends PostgreSQL metrics and
filtered logs to [Observability Warehouse].

This service has one instance. Replication, high availability, automatic
failover, and an automated database provisioning platform are out of scope.

## Architecture

```mermaid
flowchart LR
    subgraph clients["Approved client networks"]
        app["Application<br/>e.g. n8n"]
    end
    operator["Operator workstation"]
    bao["OpenBao<br/>PostgreSQL database secrets engine"]
    subgraph vm["PostgreSQL VM on store"]
        nft["nftables<br/>Port allow-list"]
        pg["PostgreSQL 19<br/>TLS + SCRAM, explicit HBA rules"]
        pgbr["pgBackRest<br/>WAL archive, full + diff backups"]
        alloy["Alloy"]
    end
    nfs[("TrueNAS NFS export<br/>pgBackRest repository")]
    acme["Cloudflare DNS-01 / Let's Encrypt"]
    collector["Observability Warehouse collector"]
    app -->|"Fetches its password"| bao
    app -->|"Verified TLS"| nft --> pg
    bao -->|"Rotates application logins over verified TLS"| nft
    operator -->|"Verified TLS for monitoring; local peer for administration"| pg
    pg -->|"archive_command"| pgbr
    pgbr -->|"Backups and WAL"| nfs
    pg -->|"Socket statistics and local logs"| alloy
    alloy -->|"OTLP HTTP metrics and logs"| collector
    vm -.->|"Certificate issuance / renewal"| acme
```

| Dependency | Type | Effect of loss |
| --- | --- | --- |
| Proxmox node and VM disk | Runtime | The database is unavailable. Disk loss needs a restore. |
| TrueNAS NFS export | Backup and recovery | Backups fail and WAL accumulates on the VM disk. Restore is impossible while it is down. |
| Cloudflare DNS and Let's Encrypt | Renewal | Renewal fails. The installed certificate keeps working until it expires. |
| Technitium API | Provisioning and maintenance | OpenTofu cannot plan or apply the service while the API is unavailable. |
| OpenBao | Password issuance and rotation | Existing sessions continue. Fresh CSI mounts and password rotations need OpenBao. The server and local recovery do not. |
| UniFi DHCP reservation and DNS name | Runtime | Clients cannot find or verify the server. |
| Observability Warehouse collector | Telemetry | PostgreSQL keeps serving clients. Telemetry can be lost after the agent's bounded retry window or when its queue fills. |

## Recommended Defaults

- Use local VM storage on `store` and a separate backup repository on TrueNAS.
  Both run on `store`: the repository is separate from the VM disk, not from
  the host. Loss of `store` can make both unavailable. Use `compute` instead
  if the VM and backups must be on different hosts.
- 2 cores, 4096 MiB of memory, and a 64 GiB disk (`vm_size`). The server uses a
  quarter of the memory for `shared_buffers`.
- Use `postgresql-19`, not the unversioned `postgresql` metapackage. Routine
  package updates stay on major version 19. PGDG also supplies pgBackRest and
  the listed PostgreSQL dependencies; all other packages come from Debian.
- A 14-day recovery window, a weekly full backup, and differential backups on
  the other nights. Continuous WAL archiving can recover more recent changes
  when the archive is current. The nightly schedule targets at most a day of
  data loss if WAL is unavailable and the latest backup succeeded.
- Encrypted pgBackRest repository on a dedicated, restricted NFS export.

## Provision the VM

Confirm the reviewed Debian 13 amd64 template, node capacity, bridge,
datastores, and firewall paths privately. This root does not change the UniFi
firewall or create a public listener. If the template is on another node,
confirm Proxmox supports copying its disks to the target datastore before
applying the full clone.

Cloud-init adds the [PGDG repository] with a repository-scoped public key
(fingerprint `B97B0AFCAA1A47F044F244A07FCC7D46ACCC4CF8`). The APT preferences
file allows only the PostgreSQL 19 server, client and JIT packages, their
shared PostgreSQL dependencies, and pgBackRest from PGDG.

Leave the guest `vm_id` unset to let the provider request an available ID from
Proxmox at creation. The assigned ID is unknown in the plan and recorded in
OpenTofu state after creation. Set `vm_id` only when an unused ID is required.
The source `template.vm_id` is always required. The VM explicitly preserves
the Debian catalogue template's UEFI, Secure Boot, and serial console settings.

1. Prepare the NFS export on TrueNAS. Allow only this VM's address. It must be
   writable by the guest's `postgres` user. Debian allocates that UID when the
   package is installed, so map the export to a dedicated TrueNAS user and set
   its ownership after the first boot (`id postgres` on the guest). An
   all-squash mapping to that user avoids UID drift on a replacement VM.
2. Copy `infrastructure/terraform.tfvars.example` to the ignored
   `infrastructure/terraform.tfvars` and supply the approved inputs.
   Set `dns_name` below `dns_zone`. Confirm the hostname has no existing record
   or other owner in Technitium. Stop on a conflict; do not overwrite or adopt
   it as part of deployment.
   `approved_client_cidrs` lists approved application source networks.
   `openbao_source_cidr` and `operator_source_cidr` are verified single-host
   sources for the plugin and named operator. The guest firewall uses their
   union; PostgreSQL also checks each role's database and source. Verify the
   effective pod source as seen on the VM rather than assuming a pod CIDR.
   Set `telemetry_otlp_http_endpoint` to the approved private collector origin
   without a signal path. Allow the VM's reserved source address on the collector
   path. Plaintext OTLP is accepted only on this source-restricted private path.
3. Run `make -C infrastructure init` and `make -C infrastructure validate` from
   this directory. With the pinned Alloy binary available, run
   `make -C infrastructure validate-telemetry`.
4. For a separately authorised deployment from canonical `main`, supply
   `PROXMOX_VE_API_TOKEN`, `PROXMOX_VE_SSH_PRIVATE_KEY`, and
   `TECHNITIUM_API_TOKEN` through the approved environment paths. Use a DNS
   token scoped to the existing zone. Set `technitium_server_url` to the
   verified HTTPS origin, or set `TF_VAR_technitium_server_url` from the
   `TECHNITIUM_SERVER_URL` provided by the credential helper. When the API uses
   a private CA, set `TECHNITIUM_CACERT` or `TECHNITIUM_CAPATH` to its trusted CA
   file or directory. Do not disable verification or fall back to HTTP.
   Run `make -C infrastructure plan` and review the saved plan. An initial apply
   creates the VM, its snippet, and its private A record. The provider obtains
   the record's value from the guest's primary DHCP lease after boot.
   Apply that unchanged plan with `make -C infrastructure apply`.
5. Use the protected `primary_mac` and `primary_ipv4` outputs to match the
   DHCP lease to the new guest. Verify `cloud-init status --wait` and key-only
   SSH over the approved management path. Reserve the lease in DHCP to keep
   the address stable. Query the private resolver from an approved client and
   verify it returns the reserved address before enrolling TLS. Do not
   publish a public A record.

Before installing packages, cloud-init writes:

- a `postgresql@.service` drop-in that skips startup until the managed
  certificate exists;
- a `createcluster.d` file that creates the cluster with data checksums, UTF-8
  encoding, and the `C.UTF-8` locale.

After installation it writes the server, firewall, and backup configuration.
On new VMs, cloud-init reloads nftables before enabling certificate timers.
Package installation can start nftables before the rules are on disk.
If the reload fails, cloud-init stops before enabling those timers.
Before TLS enrollment, verify `sudo nft list table inet postgresql` shows
the approved clients and a final drop for other PostgreSQL traffic.
An active unit alone does not confirm that the rules loaded.

An inactive PostgreSQL cluster before TLS enrollment is expected. PostgreSQL
also requires nftables to start. Cloud-init starts Debian's static QEMU guest
agent unit explicitly after package installation so Proxmox can read the DHCP
lease on the first boot. No reboot is needed for that activation.
Cloud-init registers the NFS export in
`fstab` with `noauto`, so its early `mount -a` does not contact TrueNAS.
After installing the NFS client, it starts the systemd automount; the export
is mounted only when needed. The backup timers stay off until the repository
key is enrolled and the first full backup succeeds.
Cloud-init starts pinned Alloy from the signed Grafana repository. Database
metrics require [runtime enrollment][runtime] after TLS. Fresh HBA permits
only local `postgres` peer recovery until the approved access policy is installed.

The client networks, NFS locator, and collector origin are non-secret but
private. They are rendered into cloud-init and are present in protected
OpenTofu state. Keep them in local tfvars, not in Git.

Run plan, show, and apply in a private operator terminal or capture their
output in files readable only by the operator. The DNS provider can print
the record ID, including the private zone, hostname, and address, in ordinary
progress output even when inputs are marked sensitive. Do not send raw output,
plans, state, or logs to CI, Git, or the issue tracker.

## Enroll and Verify TLS

Use verified SSH. Keep the Certbot state, account key, certificate generations,
and Cloudflare token under protected custody. No private key or token belongs in
this repository, OpenTofu state, cloud-init, or shell arguments.

1. Write the same private DNS name you verified above to the root-owned
   `/etc/postgresql-tls/domain` file with mode `0600`. Use one name, not a
   wildcard.
2. Enroll a least-privilege Cloudflare DNS token for the approved zone in
   `/etc/postgresql-tls/cloudflare.ini` with mode `0600`. Its single setting is
   `dns_cloudflare_api_token = <token>`.
3. After separate approval for external DNS challenge writes, issue the
   certificate from the guest:

   ```bash
   sudo certbot certonly --non-interactive --agree-tos \
     --email '<operator-email>' --cert-name postgresql \
     --dns-cloudflare \
     --dns-cloudflare-credentials /etc/postgresql-tls/cloudflare.ini \
     --deploy-hook /usr/local/lib/homelab-postgresql/deploy-certificate.sh \
     -d '<postgresql-fqdn>'
   ```

4. Start PostgreSQL and enable renewal:

   ```bash
   sudo systemctl start postgresql@19-main.service
   sudo systemctl enable --now certbot.timer
   ```

5. From an approved client, check the served certificate:

   ```bash
   openssl s_client -starttls postgres -connect '<postgresql-fqdn>:<postgresql-port>' \
     -verify_hostname '<postgresql-fqdn>' -verify_return_error </dev/null
   ```

The deploy hook checks that the certificate names exactly the approved DNS name,
chains to the system trust store, and matches its key. It publishes a new
generation under `/etc/postgresql-tls/` and switches the `current` link
atomically. The key is `root:postgres` with mode `0640`, which PostgreSQL accepts
for root-owned keys. For a running server, the hook reloads PostgreSQL and checks
the served certificate. If that check fails, it restores the previous link and
reloads again. The hook never starts an inactive server.

If Certbot renews the certificate but the deploy hook fails, the
`postgresql-certificate-reconcile.timer` retries installation every 15 minutes
without asking for another certificate. If PostgreSQL already serves the
renewed certificate, the check does not reload it. Inspect failures with
`journalctl -u postgresql-certificate-reconcile.service`. To retry immediately,
start that service.

The hook expects exactly one cluster. During a major upgrade it fails until
the old cluster is dropped; then start the reconciliation service again.

The daily `postgresql-certificate-expiry.timer` fails when fewer than fourteen
days remain. Keep the previous generation for rollback. Do not delete a
generation that `current` references.

## Enroll the Backup Repository

Create a dedicated repository directory named `postgresql` on the export,
writable by the mapped account. Generate a unique repository passphrase and
retain it in Proton Pass before enrollment. Also keep independent operator
access to the backup export. A restore must not depend on files from the lost
VM or on OpenBao.

Enroll the passphrase on the guest through a private administrative session.
Use `/etc/pgbackrest/conf.d/repository.conf`, owned by `root:postgres` with
mode `0640`. The only value is `repo1-cipher-pass = <passphrase>` in the
`[global]` section. Do not send it through Terraform, command arguments, or logs.
Do not change the key on an initialized repository.

Create the stanza once after TLS enrollment, then verify the first backup:

```bash
sudo -u postgres pgbackrest --stanza=main stanza-create
sudo -u postgres pgbackrest --stanza=main check
sudo systemctl start postgresql-backup@full.service
sudo systemctl start postgresql-backup-age.service
sudo systemctl enable --now postgresql-backup-full.timer \
  postgresql-backup-diff.timer postgresql-backup-age.timer
```

Until the stanza exists, WAL archiving fails and WAL stays in `pg_wal`. This is
safe for a short time. Do not run `stanza-create` again on an existing
repository; use `stanza-upgrade` after a major upgrade.

## Client Access

A client can connect only when all of these hold:

- its source address matches the applicable role's allowlist. nftables drops
  other traffic to the PostgreSQL port. The upstream firewall owns SSH access.
- it uses TLS. `hostnossl` connections are rejected. Clients should use
  `sslmode=verify-full` with the system trust store and the approved DNS name.
- it logs in with SCRAM-SHA-256. Applications use the database named after
  their login through explicit per-service rules. The OpenBao plugin and the named operator log into
  the `postgres` database instead, from their own approved sources. The
  [schema observer](#enroll-the-talos-schema-observer) can enter only `talos`.

The `postgres` superuser has no password and is rejected on every network path.
The `alloy` monitoring login is also local-only. It uses peer authentication
against the `postgres` database. It reads the public statistics views and can
list WAL segment sizes. It cannot read other sessions' query text. There are no
replication entries.

If Cilium masquerades pod egress, PostgreSQL sees the node address. Verify the
observed source on each eligible worker. A source IP does not identify a pod.
Use scoped Kubernetes egress policy and per-application login permissions as
separate controls.

Use the [runtime access procedure][access] within the existing firewall
boundary. A new network requires separate firewall review. Do not edit
bootstrap inputs for application enrollment or rerun first boot.

## Adopt an existing server

1. Confirm the canonical revision, protected state backup, guest and disk
   identity and original inputs. For the pre-Talos guest only, select
   `retain_pre_talos_bootstrap = true` in protected inputs. This reproduces
   the historical snippet, including unused files. Never execute those files.
   Keep this setting for that VM's lifetime. Leave it false for new VMs.
   Remove obsolete `talos_observer_sources` from inputs after recording
   approved hosts for runtime access.
2. Save a refreshed plan in a private directory. Inspect `tofu show` and
   `tofu show -json` privately. Require an unchanged snippet and initialization
   ID, no replacement or disk change, and both protections intact. Compare
   actions, before/after values, sensitivity and drift against a baseline
   without Talos, then with its policy and a narrower policy. Runtime changes
   must add no infrastructure actions. Investigate unrelated updates separately.
   Never apply an errored or comparison plan. A mismatch stops adoption:
   do not ignore drift, remove state or disable protection.
3. Inventory every database, owner, ACL, role membership, current and
   intermittent client, source address, scheduled workflow, active execution,
   payload volume and monitor. Compare the actual named operator and HBA
   rules against fresh TLS sessions. Confirm console and local peer recovery.
   The historical snippet is not evidence of active account names.
4. Verify a [restore drill](#restore-drill), WAL coverage, payload backup
   and independent custody of the original [n8n key][n8n]. In isolation
   restore matching database, payloads and key. Block external triggers and
   egress. Prove credential decryption with a safe workflow and check counts,
   owners, grants and telemetry. Record recovery point and elapsed time.
5. After cutover approval, run the [adoption checks][runtime] with creation
   disabled. For the existing administrative login use the
   [pre-Talos check](runtime/README.md#existing-n8n-administrator).
   Preserve the n8n login, database, OpenBao connection and static
   role. Verify telemetry SQL and Alloy before retiring the legacy startup
   writer with `sudo systemctl disable postgresql-telemetry-role.service`
   if present. Record its prior enablement for rollback. Install [access][access]
   separately. Repeat fresh logins, workflow and telemetry checks. Test
   rotation only in an approved window with controlled consumer replacement.
6. On failure restore the prior access policy and unit enablement. Verify
   previous clients and pause further enrollment. Do not roll back shared
   data. Keep ALE-102 blocked until redacted plans and live checks are recorded.

In-place adoption needs no planned restart or data loss. Only consider n8n
reconfiguration if adoption fails. First document the cause, verified restore,
original key custody, job drain, proposed outage, data at risk and a timed
return to the old release, database and payloads. Obtain separate explicit
approval before disruption, account changes, reset, replacement or loss.

[runtime]: runtime/README.md
[access]: runtime/README.md#client-access
[n8n]: ../n8n/README.md

## Enroll the Operator and n8n

On a fresh cluster, follow [runtime enrollment][runtime]. Enroll the operator
first, then telemetry. Install [access][access] for these two identities and
verify recovery before creating application roles. Enroll n8n separately and
include its verified sources before connecting OpenBao. Recheck existing
clients after reload and test new logins when credentials are ready. Existing guests use
[adoption](#adopt-an-existing-server) instead.

- The named operator login for remote diagnostics has
  `pg_monitor`, not superuser rights. Generate and save its unique password in
  **Proton Pass**, then set it with `\password <verified-login>` in a private
  `sudo -u postgres psql -X` session. Verify the named login over TLS and verify
  local peer administration separately. Use SSH/console and the local
  `postgres` account for privileged work or password reset, even if OpenBao is
  sealed. Do not set a network password for `postgres`.
- `n8n` owns only its database and application schema. It has no password
  until OpenBao sets one and cannot administer the server.
- `openbao_n8n` can manage `n8n` but is not a superuser. PostgreSQL requires
  `CREATEROLE` and administration of the target role for the standard password
  change. This lets the plugin take control of the n8n login; it is not an
  isolation boundary from n8n data. Do not grant it other role memberships.

Have the OpenBao administrator prepare the shared `database` engine if it is
not already present. In a protected session, set a temporary plugin password
with `\password openbao_n8n`, then supply it to the [PostgreSQL plugin] over
stdin or a protected file, never as a CLI argument. On that connection use
`sslmode=verify-full`, `password_authentication=scram-sha-256`, and permit only
the `n8n` static role. Use the private PostgreSQL hostname and PostgreSQL's
maintenance database. Once the connection works, use the connection's
`rotate-root` endpoint to retire the temporary password; this rotates the
plugin login, not the PostgreSQL superuser.

Create the `n8n` static role for the existing `n8n` login; OpenBao sets its
first password immediately. Set `rotation_period` in consultation with the
consumer: OpenBao schedules rotation as soon as the role exists. Use a bounded
test role or an agreed initial period for onboarding, then verify the rollout
before relying on recurrent rotation. The runtime credential is served from
`database/static-creds/n8n`; there is no KV copy.

The operator selected the deployed PostgreSQL 19 server for n8n. Verify a fresh
TLS connection and successful n8n migrations before exposing the service.
Check [n8n's support window] separately; local acceptance does not establish
upstream support.

The [n8n service](../n8n/README.md) owns the Kubernetes service account,
exact-path read policy, CSI mount, and Helm wiring. Do not let the workload
rotate passwords or administer the engine. Test a fresh verified TLS connection with
the new password after rotation and controlled n8n pod replacement, and
confirm the old password fails on a fresh connection.

## Enroll Talos Sentinel

The PostgreSQL operator owns the database, TLS certificate and pgBackRest
recovery. The OpenBao administrator owns rotation. The workload owner
supplies the verified database hostname and CA, and mounts the current
password from `database/static-creds/talos`. Never put passwords in
OpenTofu, cloud-init, Git, command arguments or logs.

1. Complete the shared cluster and operator setup first. Check that
   `PUBLIC` has no `CONNECT` on `postgres` or `template1`, and that the
   Talos roles and database do not exist. Confirm the worker source
   addresses and OpenBao source as described in [client access](#client-access).
2. Under approval run [runtime enrollment][runtime] with `app=talos`
   and `create_missing=true`. Verify again with creation disabled.
3. Follow [access installation][access] with the existing clients plus
   `--talos` for each verified source. Recheck existing clients immediately.
   Verify new logins after step 4.

   Both logins start without passwords. If enrollment stops, inspect
   roles, grants and the database's `datallowconn` before continuing.
   Do not drop a database or rerun first boot.
4. Use the [plugin enrollment procedure](#enroll-the-operator-and-n8n)
   with a separate connection, login `openbao_talos`, and only the `talos`
   static role. Rotate the plugin password, then enable the static role.
   The plugin can take over `talos` through its role administration
   privilege. Keep its credentials separate from the workload and n8n.
5. With verified TLS and fresh connections, check that `talos` can run
   migrations in its own database. Confirm the two application logins
   cannot enter each other's databases and that each plugin cannot
   rotate the other login. Reject non-TLS connections. After rotation,
   wait for CSI refresh, verify a new connection and confirm the old
   password fails. Existing sessions do not prove rotation.

Before accepting deliveries, confirm a successful backup and an isolated
restore that includes Talos data and grants. After a restore, keep intake
paused until the OpenBao administrator reconciles both Talos passwords
and the workload owner verifies fresh connections and stored deliveries.

### Enroll the Talos schema observer

Keep promotion paused. Wait for the approved seed to create the SQLx
ledger. Verify that `talos` owns it and that `PUBLIC` has no access to
application tables or permission to create objects in `public`.

1. Verify observer worker sources inside `approved_client_cidrs`.
   Leave observer access closed until the SQL checks pass.
2. Check for other clients that rely on large-object creation in `talos`.
   Enrollment removes public execution of `lo_create`, `lo_creat` and
   `lo_from_bytea` in this database and grants it to the workload owner.
   The observer's read-only default alone cannot prevent those writes.
   Run once after approval:

   ```bash
   sudo -u postgres psql -Xw -h /var/run/postgresql -d talos -f observer.sql
   ```

3. Follow [access installation][access] with `--observer` for each verified
   source. Recheck existing clients. The login has no password initially.
   Use the protected `psql` password
   prompt with SCRAM and enroll the matching libpq password file in a
   dedicated observer record in OpenBao. Do not delegate this login to
   the workload rotation role. Keep its password out of command arguments,
   plans and logs.
4. On fresh connections with verified TLS, check that `talos_observer`
   can read `version`, `success` and `checksum` in `public._sqlx_migrations`.
   Confirm that other columns, application tables, writes, other databases,
   non-TLS access and unlisted sources fail. Repeat after restore or ledger
   replacement. Grants do not follow a recreated table.

For rotation, pause promotion, replace the password and record, then
verify a new session and rejection of the old password. To disable access,
set the role to `NOLOGIN`, end its sessions and remove the source grants.
Never roll back the shared cluster to undo an application release.

## Backups and Failure Visibility

pgBackRest writes to the NFS export mounted on demand at `/mnt/pgbackrest`.
PostgreSQL archives each WAL segment with `archive-push`. Timers run:

| Unit | Schedule | Purpose |
| --- | --- | --- |
| `postgresql-backup-full.timer` | Weekly | Full backup, then retention expiry |
| `postgresql-backup-diff.timer` | Daily except the full-backup day | Differential backup |
| `postgresql-backup-age.timer` | Hourly | Fails if the last recorded backup success is missing or older than 36 hours |

Each backup runs `pgbackrest check` first. Only a successful backup updates the
timestamp at `/var/lib/homelab-postgresql-backup/last-success` on the VM disk.
The age check reads that file, not NFS. It can report a stale backup even if
the backup job is still blocked on storage or its mount failed. A fresh
timestamp records a successful run; it does not prove the repository is
currently reachable or restorable. Missed scheduled runs start at the next
boot. Inspect failed jobs and stale backup signals with:

```bash
systemctl --failed
journalctl -u 'postgresql-backup@*' -u postgresql-backup-age.service
sudo -u postgres pgbackrest --stanza=main info
```

WAL archive failures do not stop the server. WAL then accumulates in `pg_wal`
and can fill the VM disk. Check the archiver:

```bash
sudo -u postgres psql -c 'SELECT archived_count, failed_count, last_failed_wal, last_failed_time FROM pg_stat_archiver'
```

These backup signals are local to the guest. Before declaring recovery
acceptance, configure the operator's external monitor for failed or stale
backups and verify notifications both when the age check fails independently
of repository I/O and when the VM cannot report. The telemetry pipeline does
not export these backup checks or configure a notification channel.

## Verify Central Telemetry

Alloy scrapes connection, transaction, lock, and WAL metrics and sends them to
Mimir. In Grafana, look for metric names starting with
`pg_stat_database_xact_commit`, `pg_locks_count`, and `pg_wal_`. Filter by
the `postgresql` job and the VM's private DNS name as its instance. Allow two
scrape intervals before diagnosing missing samples.

In Loki, select `service_name="postgresql"` and the VM's `host_name`. An
approved test connection produces a `connection authorized` event. Exported
logs contain the timestamp, severity, SQLSTATE, and a short description for
recognized events. They do not contain full messages, SQL, parameters, or
continuation lines. Use the VM's local log for those details. The agent starts
by tailing new entries and keeps its read position across restarts. Rotation
truncates the active file in place, preserving Alloy's read ACL, and moves
the copies into the root-only `/var/log/postgresql/archive` directory. Keep the
service's logrotate configuration when updating `postgresql-common`.

Verify a fresh metric and a new connection event after log rotation and an
Alloy restart. From an unapproved source, verify that the OTLP listener is
unreachable. Test loss of the telemetry path without interrupting other
producers: PostgreSQL must still accept a verified client connection, and
Alloy must export fresh telemetry when the path returns.

If metrics are missing, check Alloy peer access, `CONNECT` and WAL function
grants, and the `alloy.service` journal. To suspend telemetry on the VM, run
`sudo systemctl disable --now alloy.service`. This does not stop PostgreSQL.
Re-enable Alloy after correcting the agent or network configuration.

## Restore Drill

Run an isolated restore at least after the first backup and after major
upgrades. It restores into a scratch directory on the same VM and starts a
temporary, socket-only instance with archiving off. It needs free disk space
equal to the database size. Run it on a scratch VM instead when space is short.

1. Restore the newest backup to a consistent point:

   ```bash
   sudo -u postgres install -d -m 0700 /var/lib/postgresql/restore-drill /var/lib/postgresql/restore-drill-socket
   sudo -u postgres pgbackrest --stanza=main --pg1-path=/var/lib/postgresql/restore-drill \
     --type=immediate --target-action=promote --archive-mode=off restore
   ```

2. Add a minimal configuration. Debian keeps the live configuration in `/etc`,
   so the backup has none:

   ```bash
   printf "listen_addresses = ''\nport = <drill-port>\nunix_socket_directories = '/var/lib/postgresql/restore-drill-socket'\n" |
     sudo -u postgres tee /var/lib/postgresql/restore-drill/postgresql.conf >/dev/null
   echo 'local all postgres peer' | sudo -u postgres tee /var/lib/postgresql/restore-drill/pg_hba.conf >/dev/null
   sudo -u postgres touch /var/lib/postgresql/restore-drill/pg_ident.conf
   sudo -u postgres /usr/lib/postgresql/19/bin/pg_ctl -D /var/lib/postgresql/restore-drill \
     -l /var/lib/postgresql/restore-drill.log -w -t 600 start
   ```

3. Verify data and permissions. Compare with the same queries on the live server:

   ```bash
   drill='sudo -u postgres psql -h /var/lib/postgresql/restore-drill-socket -p <drill-port>'
   $drill -Atc 'SELECT pg_is_in_recovery()'          # expect f
   $drill -c '\l' -c '\du'
   $drill -Atc "SELECT has_database_privilege('n8n', 'n8n', 'CREATE'), has_database_privilege('n8n', 'postgres', 'CONNECT')"  # expect t|f
   $drill -d n8n -Atc "SELECT nspowner::regrole FROM pg_namespace WHERE nspname = 'public'"  # expect n8n
   $drill -d n8n -c 'SELECT count(*) FROM <representative-table>'
   ```

4. Stop and remove the drill instance:

   ```bash
   sudo -u postgres /usr/lib/postgresql/19/bin/pg_ctl -D /var/lib/postgresql/restore-drill -m fast stop
   sudo rm -rf /var/lib/postgresql/restore-drill /var/lib/postgresql/restore-drill-socket /var/lib/postgresql/restore-drill.log
   ```

The drill proves data, roles, ownership, and grants. It does not cover TLS,
`pg_hba.conf`, or nftables. Verify runtime access, certificate enrollment
and the firewall separately. Record the drill result in the tracker.

## Upgrades

- **Minor releases:** in an approved window, run `sudo apt-get update`, then
  `sudo apt-get install --only-upgrade postgresql-19 pgbackrest`. This updates
  the existing cluster in place; a service restart drops connections briefly.
  Check the running server version with
  `sudo -u postgres psql -Atc 'SHOW server_version'`.
- **Major releases:** plan them as a separate operation. Take and verify a fresh
  full backup first. On the existing guest, add the target major's server, client
  and JIT packages to the allowlist in `/etc/apt/preferences.d/postgresql-pgdg`.
  Keep the current major and shared packages allowed during migration, and leave
  all other PGDG packages blocked. Refresh APT indexes and check the target
  candidate with `apt-cache policy` before installing it. Run `pg_upgradecluster`,
  update `pg1-path` in `/etc/pgbackrest.conf`, run
  `pgbackrest --stanza=main stanza-upgrade`, and take a new full backup. Check
  that the new cluster kept the `conf.d` settings and `pg_hba.conf`. Drop the old
  cluster only after verification. Remove the old major's packages from the
  live allowlist once no longer needed, then run the TLS hook again. For new
  guests, update `postgresql_major` in `infrastructure/cloud-init.tf`; the
  bootstrap allowlist, log path, and ACL follow that value.
  Update and verify those telemetry files on an in-place upgrade as well as
  the examples in this README.

Changing cloud-init does not update an existing guest. A snippet change can
require VM replacement. Review the plan before applying it.

For the first move from PostgreSQL 17 to 19, a fresh VM without a restore is
appropriate only if the operator confirms the old cluster has no data to keep
and the intended backup directory is absent or empty. Preserve any repository
already there and use a separate empty destination instead. Keep the existing
VM protected until the replacement is authorized. After replacement,
reserve the new lease, verify private DNS, re-enroll TLS and the operator
login, then enroll the encrypted repository and verify a PostgreSQL 19
backup and isolated restore. Do not restore a PostgreSQL 17 physical backup
into a PostgreSQL 19 cluster.

## Data Ownership and Replacement

| Data | Location | Owner and recovery |
| --- | --- | --- |
| Database cluster | `/var/lib/postgresql/19/main` on the VM disk | pgBackRest backups and WAL on NFS |
| Server configuration | `/etc/postgresql/19/main`, `/etc/pgbackrest.conf`, `/etc/nftables.conf` | Cloud-init on a new VM; local edits must be repeated |
| TLS state | `/etc/letsencrypt`, `/etc/postgresql-tls` | Re-enroll on a new VM |
| Backup encryption passphrase | Proton Pass and protected guest config | Recover before the NFS restore |
| Named operator password | Proton Pass | Verify or reset through the local peer path after restore |
| Application and plugin passwords | OpenBao database engine | Restore can recover older verifiers; reset the plugin locally, re-enroll the connection, and rotate the application role before clients return |
| OpenTofu state | Local, protected | Back it up separately |

The VM has Proxmox protection and `prevent_destroy`. Neither is a backup.
Destroying the VM deletes its disk and every change since the last archived WAL
segment. On a replacement VM, verify the target cluster is stopped, newly
initialized, and has no useful data. Then restore the database files before
starting the cluster. Never run a delta restore over an existing service:

```bash
sudo -u postgres pgbackrest --stanza=main --delta restore
sudo systemctl start postgresql@19-main.service
```

The replacement must keep the same NFS ownership mapping and re-enroll the
repository key. Keep clients blocked until recovery, role privileges, and
credential reconciliation have been verified. This replacement path is
unrehearsed.

## Troubleshooting

If an interrupted apply leaves the expected VM running without a state
binding, do not reuse the create plan. Check the VM's node, disk, primary NIC,
and attached snippet against the reviewed plan. After separate authorization,
import only that VM using the `<node>/<vm-id>` identity and inspect a fresh
plan. The provider does not reconstruct clone provenance or guest-agent
address wait settings on import, so the plan can propose replacing the VM.
Keep deletion protection enabled. Stop if the plan proposes VM changes and
review any replacement separately.

- **PostgreSQL does not start:** check `systemctl status postgresql@19-main` for
  an unmet condition. The managed certificate is probably missing; enroll TLS.
- **Cloud-init:** check `cloud-init status --long` and
  `/var/log/cloud-init-output.log`. Check `pg_lsclusters` for the cluster.
- **Client is refused:** check its source address against the approved networks,
  `sudo nft list ruleset`, and the connection log in
  `/var/log/postgresql/postgresql-19-main.log`. A `pg_hba.conf` rejection names
  the matched line.
- **Backups fail:** check that `/mnt/pgbackrest` mounts, that `postgres` can write
  to it, and the logs in `/var/log/pgbackrest/`.
- **Guest agent or address:** check `qemu-guest-agent` and the DHCP reservation.

## Remaining Risk

- The VM and the encrypted TrueNAS backup share `store`. A VM disk failure and
  a host failure have different recovery paths. Loss of `store` can take both
  offline; there is no off-host PostgreSQL copy in this design.
- A long NFS outage lets WAL fill the VM disk. Watch `pg_stat_archiver` and disk
  use.
- Backup alerts are local systemd failures until external monitoring watches them.
- The restore and replacement paths are documented but not yet rehearsed.

[PostgreSQL plugin]: https://openbao.org/docs/secrets/databases/postgresql/
[Observability Warehouse]: ../observability-warehouse/README.md
[PGDG repository]: https://www.postgresql.org/download/linux/debian/
[n8n's support window]: https://docs.n8n.io/deploy/host-n8n/configure-n8n/choose-n8ns-database#supported-postgresql-versions
