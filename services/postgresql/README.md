# PostgreSQL

A private, shared PostgreSQL server for homelab applications. It runs as one
Debian 13 VM with the distribution's PostgreSQL 17 and pgBackRest packages.
Each application gets its own login role and database. n8n is the first
consumer. `infrastructure/` owns the VM and its first-boot configuration.

This service has one instance. Replication, high availability, automatic
failover, and an automated database provisioning platform are out of scope.

## Architecture

```mermaid
flowchart LR
    subgraph clients["Approved client networks"]
        app["Application<br/>e.g. n8n"]
    end
    operator["Operator workstation"]
    bao["OpenBao<br/>Application password custody"]
    subgraph vm["PostgreSQL VM — default node store"]
        nft["nftables<br/>Port allow-list"]
        pg["PostgreSQL 17<br/>TLS + SCRAM, pg_hba sameuser"]
        tool["postgresql-app<br/>Role and database onboarding"]
        pgbr["pgBackRest<br/>WAL archive, full + diff backups"]
    end
    nfs[("TrueNAS NFS export<br/>pgBackRest repository")]
    acme["Cloudflare DNS-01 / Let's Encrypt"]
    app -->|"Fetches its password"| bao
    app -->|"Verified TLS"| nft --> pg
    operator -->|"Stores password"| bao
    operator -->|"Pipes password over verified SSH"| tool --> pg
    pg -->|"archive_command"| pgbr
    pgbr -->|"Backups and WAL"| nfs
    vm -.->|"Certificate issuance / renewal"| acme
```

| Dependency | Type | Effect of loss |
| --- | --- | --- |
| Proxmox node and VM disk | Runtime | The database is unavailable. Disk loss needs a restore. |
| TrueNAS NFS export | Backup and recovery | Backups fail and WAL accumulates on the VM disk. Restore is impossible while it is down. |
| Cloudflare DNS and Let's Encrypt | Renewal | Renewal fails. The installed certificate keeps working until it expires. |
| OpenBao | Credential custody | Existing sessions continue. Clients that fetch their password at start cannot start. The server itself needs no OpenBao secrets. |
| UniFi DHCP reservation and DNS name | Runtime | Clients cannot find or verify the server. |

## Recommended Defaults

These defaults were chosen without a separate operator decision. Override them
in the ignored `terraform.tfvars` where an input exists.

- Placement on `store`, because this is a persisted-data workload. Override with
  `target.node_name`. TrueNAS also runs on `store`; see [Remaining risk].
- 2 cores, 4096 MiB of memory, and a 64 GiB disk (`vm_size`). The server uses a
  quarter of the memory for `shared_buffers`.
- Debian packages only: `postgresql-17`, `postgresql-common`, and `pgbackrest`.
  No third-party APT repository.
- Two full backups retained (`backup_retention_full`), a weekly full backup, and
  daily differential backups. Continuous WAL archiving covers the time between.
- No pgBackRest repository encryption. Restrict the NFS export instead.

## Provision the VM

Confirm the reviewed Debian 13 amd64 template, node capacity, bridge,
datastores, unique VM ID, DHCP reservation, private DNS name, and firewall paths
privately. This root does not change DNS or the UniFi firewall. It creates no
public listener.

1. Prepare the NFS export on TrueNAS. Allow only this VM's address. It must be
   writable by the guest's `postgres` user. Debian allocates that UID when the
   package is installed, so map the export to a dedicated TrueNAS user and set
   its ownership after the first boot (`id postgres` on the guest). An
   all-squash mapping to that user avoids UID drift on a replacement VM.
2. Copy `infrastructure/terraform.tfvars.example` to the ignored
   `infrastructure/terraform.tfvars` and supply the approved inputs.
   `approved_client_cidrs` lists the IPv4 networks that may connect. The same
   list feeds `pg_hba.conf` and the guest firewall.
3. Run `make -C infrastructure init` and `make -C infrastructure validate` from
   this directory.
4. For a separately authorised deployment from canonical `main`, supply
   `PROXMOX_VE_API_TOKEN` and `PROXMOX_VE_SSH_PRIVATE_KEY` outside the
   configuration. Run `make -C infrastructure plan`, review the saved plan, then
   apply that unchanged plan with `make -C infrastructure apply`.
5. Verify `cloud-init status --wait`, the reserved address, and key-only SSH over
   the approved management path.

Before installing packages, cloud-init writes:

- a `postgresql@.service` drop-in that skips startup until the managed
  certificate exists;
- a `createcluster.d` file that creates the cluster with data checksums, UTF-8
  encoding, and the `C.UTF-8` locale.

After installation it writes the server `conf.d` settings, `pg_hba.conf`,
`/etc/pgbackrest.conf`, and `/etc/nftables.conf`, then enables nftables and the
timers. An inactive PostgreSQL cluster before TLS enrollment is expected.
Backup and backup-age units fail until the first backup exists.

The client networks and NFS locator are non-secret but private. They are
rendered into cloud-init and are present in protected OpenTofu state. Keep them
in local tfvars, not in Git.

## Enroll and Verify TLS

Use verified SSH. Keep the Certbot state, account key, certificate generations,
and Cloudflare token under protected custody. No private key or token belongs in
this repository, OpenTofu state, cloud-init, or shell arguments.

1. Write the server's approved private DNS name to the root-owned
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
   sudo systemctl start postgresql@17-main.service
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

The hook expects exactly one cluster. During a major upgrade it fails until the
old cluster is dropped; run it again with
`sudo RENEWED_LINEAGE=/etc/letsencrypt/live/postgresql /usr/local/lib/homelab-postgresql/deploy-certificate.sh`.

The daily `postgresql-certificate-expiry.timer` fails when fewer than fourteen
days remain. Keep the previous generation for rollback. Do not delete a
generation that `current` references.

## Create the Backup Stanza

The stanza needs a running server, so create it once after TLS enrollment:

```bash
sudo -u postgres pgbackrest --stanza=main stanza-create
sudo -u postgres pgbackrest --stanza=main check
sudo systemctl start postgresql-backup@full.service
sudo systemctl start postgresql-backup-age.service
```

Until the stanza exists, WAL archiving fails and WAL stays in `pg_wal`. This is
safe for a short time. Do not run `stanza-create` again on an existing
repository; use `stanza-upgrade` after a major upgrade.

## Client Access

A client can connect only when all of these hold:

- its source address is in `approved_client_cidrs`. nftables drops other
  traffic to the PostgreSQL port. SSH is not restricted.
- it uses TLS. `hostnossl` connections are rejected. Clients should use
  `sslmode=verify-full` with the system trust store and the approved DNS name.
- it logs in with SCRAM-SHA-256 to the database whose name matches its role
  (`sameuser`). So onboarding a new application needs no `pg_hba.conf` change.

The `postgres` superuser has no password and is rejected on every network path.
It is reachable only through local peer authentication. There are no
replication entries.

Kubernetes clients usually reach the server with their node address, because
Cilium masquerades pod egress. Approve the node networks, not pod networks. This
is a network-level boundary: every pod on an approved node can reach the port,
and the role password is the per-application control.

To change the approved networks on an existing guest, update the tfvars for
future guests, then edit `/etc/postgresql/17/main/pg_hba.conf` and
`/etc/nftables.conf` on the guest under an approved change. Apply them with
`sudo systemctl reload postgresql@17-main.service` and
`sudo systemctl reload nftables.service`. Changing cloud-init does not update an
existing guest. Do not rerun first boot.

## Onboard and Rotate an Application

Run the guest-local `postgresql-app` tool as root over verified SSH. It reads the
password from standard input, computes a SCRAM-SHA-256 verifier locally, and
sends only the verifier to the server. The plaintext never enters SQL text,
server logs, arguments, or the environment.

```bash
openssl rand -base64 32 | bao kv put <kv-mount>/<app-path> password=-
bao kv get -field=password <kv-mount>/<app-path> |
  ssh <admin>@<postgresql-host> sudo postgresql-app create n8n
```

```text
postgresql-app create [--connection-limit N] APP
postgresql-app rotate APP
```

- `APP`: required. 1-31 lowercase letters, digits, or underscores, starting with
  a letter. `postgres`, `template0`, `template1`, `public`, and `pg_` names are
  refused. It names both the role and the database.
- `--connection-limit N`: optional, `create` only. Integer from 1 to 500.
  Default 20.
- Standard input: the password, 16-1024 printable ASCII characters without
  spaces. One trailing newline is ignored. A terminal is refused, so the password
  is never typed or echoed.

`create` refuses an existing role or database. It creates a login role with no
superuser, database creation, role creation, replication, or RLS bypass rights.
It creates the database owned by that role and revokes `PUBLIC` access. In the
new database it makes the role the owner of the `public` schema, so the
application can create and migrate its own objects. It also revokes `PUBLIC`
access to the `postgres` and `template1` databases. If it fails partway, inspect
the role and database with `psql` as `postgres` and drop the partial objects
before retrying.

`rotate` replaces the password of an existing, unprivileged application role.
Store the new password in OpenBao first, then pipe it to
`sudo postgresql-app rotate <app>`. Existing sessions stay connected; restart the
consumer so it reconnects with the new password.

The tool exits with status 1 and a message on standard error when validation or
`psql` fails. Consumers fetch their own password from OpenBao. This service
creates no OpenBao access roles.

## Backups and Failure Visibility

pgBackRest writes to the NFS export mounted on demand at `/mnt/pgbackrest`.
PostgreSQL archives each WAL segment with `archive-push`. Timers run:

| Unit | Schedule | Purpose |
| --- | --- | --- |
| `postgresql-backup-full.timer` | Weekly | Full backup, then retention expiry |
| `postgresql-backup-diff.timer` | Daily except the full-backup day | Differential backup |
| `postgresql-backup-age.timer` | Daily | Fails if the stanza is unhealthy or the newest backup is older than 36 hours |

Each backup runs `pgbackrest check` first. Missed runs start at the next boot.
A failed run leaves a failed unit:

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

These signals are local to the guest. Alert on failed units or the backup-age
unit from external monitoring separately; this root adds none.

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
   sudo -u postgres /usr/lib/postgresql/17/bin/pg_ctl -D /var/lib/postgresql/restore-drill \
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
   sudo -u postgres /usr/lib/postgresql/17/bin/pg_ctl -D /var/lib/postgresql/restore-drill -m fast stop
   sudo rm -rf /var/lib/postgresql/restore-drill /var/lib/postgresql/restore-drill-socket /var/lib/postgresql/restore-drill.log
   ```

The drill proves data, roles, ownership, and grants. It does not cover TLS,
`pg_hba.conf`, or nftables, which come from cloud-init and the certificate
enrollment, not the backup. Record the drill result in the tracker.

## Upgrades

- **Minor releases:** install them with APT in an approved window, for example
  `sudo apt-get install --only-upgrade postgresql-17 pgbackrest`. The package
  restarts the cluster, which drops connections briefly.
- **Major releases:** plan them as a separate operation. Take and verify a fresh
  full backup first. Install the new server package, run `pg_upgradecluster`,
  update `pg1-path` in `/etc/pgbackrest.conf`, run
  `pgbackrest --stanza=main stanza-upgrade`, and take a new full backup. Check
  that the new cluster kept the `conf.d` settings and `pg_hba.conf`. Drop the old
  cluster only after verification, then run the TLS hook again. Update the
  `postgresql_major` local in `infrastructure/cloud-init.tf` and the unit names
  in this README in the same change.

Changing cloud-init does not update an existing guest.

## Data Ownership and Replacement

| Data | Location | Owner and recovery |
| --- | --- | --- |
| Database cluster | `/var/lib/postgresql/17/main` on the VM disk | pgBackRest backups and WAL on NFS |
| Server configuration | `/etc/postgresql/17/main`, `/etc/pgbackrest.conf`, `/etc/nftables.conf` | Cloud-init on a new VM; local edits must be repeated |
| TLS state | `/etc/letsencrypt`, `/etc/postgresql-tls` | Re-enroll on a new VM |
| Application passwords | OpenBao | Rotate if the server or OpenBao entry is lost |
| OpenTofu state | Local, protected | Back it up separately |

The VM has Proxmox protection and `prevent_destroy`. Neither is a backup.
Destroying the VM deletes its disk and every change since the last archived WAL
segment. Replacing it means a new VM, TLS enrollment, and a restore before the
first start:

```bash
sudo -u postgres pgbackrest --stanza=main --delta restore
sudo systemctl start postgresql@17-main.service
```

The replacement must keep the same NFS ownership mapping. This replacement path
is unrehearsed.

## Troubleshooting

- **PostgreSQL does not start:** check `systemctl status postgresql@17-main` for
  an unmet condition. The managed certificate is probably missing; enroll TLS.
- **Cloud-init:** check `cloud-init status --long` and
  `/var/log/cloud-init-output.log`. Check `pg_lsclusters` for the cluster.
- **Client is refused:** check its source address against the approved networks,
  `sudo nft list ruleset`, and the connection log in
  `/var/log/postgresql/postgresql-17-main.log`. A `pg_hba.conf` rejection names
  the matched line.
- **Backups fail:** check that `/mnt/pgbackrest` mounts, that `postgres` can write
  to it, and the logs in `/var/log/pgbackrest/`.
- **Guest agent or address:** check `qemu-guest-agent` and the DHCP reservation.

## Remaining Risk

- TrueNAS runs on `store`. With the default placement, losing `store` loses both
  the database and its backups. Keep a second copy outside that failure domain,
  for example TrueNAS replication off the host.
- The repository is unencrypted at rest. Anyone with access to the NFS export can
  read the data. Repository encryption needs a protected key and is a possible
  follow-up.
- A long NFS outage lets WAL fill the VM disk. Watch `pg_stat_archiver` and disk
  use.
- Backup alerts are local systemd failures until external monitoring watches them.
- The restore and replacement paths are documented but not yet rehearsed.

[Remaining risk]: #remaining-risk
