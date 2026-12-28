# PostgreSQL 19 runtime enrollment

Run `bash rehearse.sh` with rootless Podman to exercise fresh enrollment,
adoption and refusal of unsafe privileges in a disposable, network-isolated
cluster. Expected denials print errors. A nonzero exit means the drill failed.

For approved operations, copy this reviewed directory over verified SSH.
Run one operator at a time from a trusted directory on the guest. Use the
local peer connection, with a second console open for recovery.

```bash
sudo -u postgres psql -Xw -h /var/run/postgresql -d postgres \
  -v operator='<verified-login>' -v fresh=false -f operator.sql
sudo -u postgres psql -Xw -h /var/run/postgresql -d postgres \
  -v app=n8n -v create_missing=false -f service.sql
```

These commands check existing objects. Stop on any mismatch. Confirm all
memberships, owners, grants and actual clients separately before adoption.
Never infer the operator name from the original snippet. Do not use creation
flags to repair a failed check.

### Existing n8n administrator

For the pre-Talos deployment with a separately verified **administrator**,
use this read-only check instead of `operator.sql` and `service.sql` for
n8n. Never use this profile to create roles or relax a failed check on a
monitor-only installation.

```bash
sudo -u postgres psql -Xw -h /var/run/postgresql -d n8n \
  -v operator='<verified-administrator>' -f adopt-n8n.sql
```

Confirm the login independently over verified TLS and compare it with the
single-host maintenance rule. The administrator has `CREATEDB`, `CREATEROLE`,
`pg_monitor` and explicit administration and `SET ROLE` access to n8n and
its plugin. Treat this identity as capable of taking control of n8n.
Do not copy that arrangement to new services. An unexpected grantor, role,
membership option or database grant stops adoption. Check this profile before
adding other plugins. It expects only the built-in monitoring hierarchy, no
non-owner grants on `template1`, and only operator, plugin and Alloy `CONNECT`
and public temporary-table access on `postgres`.

The n8n database owner controls `public` through `pg_database_owner`.
The check permits `PUBLIC USAGE` on this schema only with owner-only database
access. It rejects public creation and additional table or column grants.
It does not review function bodies, other schemas, HBA or firewall rules.
Review those separately. The check always rolls back and makes no changes.
Run `bash rehearse-adoption.sh` to test the historical grants and rejection
cases in an isolated PostgreSQL 19 container.

### Telemetry and new installations

For an existing Alloy login check `CONNECT` on `postgres` and `EXECUTE`
on `pg_catalog.pg_ls_waldir()` with `has_database_privilege` and
`has_function_privilege`. A previous public revocation can prevent new
connections. Under explicit approval run `telemetry.sql` as local `postgres`
to reconcile missing permissions. Require a fresh `sudo -u alloy psql -Xw
-h /var/run/postgresql -d postgres -c 'SELECT count(*) FROM pg_ls_waldir()'`
before replacing existing access rules. Recheck after reload.

On a **new cluster** only, use `fresh=true` once to create the named monitor
and revoke public maintenance access. Set its password privately with
`\password <verified-login>` and retain independent recovery custody.
Never set a password on the local `postgres` recovery account. Run `telemetry.sql`
with the same local connection to enroll Alloy after the revocation.
For each approved new database use `create_missing=true` with `app=n8n`
or `app=talos`. Repeat with `false` to verify adoption. Database creation
cannot run in a transaction. If interrupted, inventory the committed roles,
database connection flag and ACLs. Keep access closed pending review.

New logins have no password. Follow the [OpenBao enrollment procedure][bao]
only for new credentials. Never recreate an existing static role: that can
rotate its password. The SQL does not enable network access.

[bao]: ../README.md#enroll-the-operator-and-n8n

## Client access

Keep the existing session and a separate local peer session open. Inventory
the active HBA file, includes, role names and observed sources. Check the
firewall separately. This command prints a **complete replacement**. Omitted
applications lose access, including their rotation login. Include every
verified worker, even when adding only one new service.

```bash
python3 access.py --operator '<verified-login>' \
  --operator-source '<operator-ip>/32' --plugin-source '<plugin-ip>/32' \
  --network '<approved-cidr>' --n8n '<worker-ip>/32' >candidate
```

Repeat `--network`, `--n8n`, `--talos` and `--observer` as needed. The last
three take only verified IPv4 `/32` sources inside approved networks.
Leave the observer out until [ledger enrollment][observer] succeeds. Run
`observer.sql` as local `postgres` after the seed, then repeat to check
access. Inspect other schemas, functions and grants separately.

### Approved installation and rollback

1. Use `SHOW hba_file` to locate the active file. Review the entire diff,
   including peer recovery, monitoring and existing plugin access. Stop for
   unexpected rules or missing clients. Keep a protected, metadata-preserving
   copy. Pause concurrent configuration management, reloads and certificate
   renewal hooks for this window. Do not restart the cluster.
2. Install the candidate under a temporary name in the same directory with
   the original owner and permissions. Rename it atomically over the active
   file. Before reload, query `SELECT * FROM pg_hba_file_rules ORDER BY
   rule_number` privately as local `postgres`. On any error or unexpected
   match order restore the original atomically and stop.
3. Under approval, run `SELECT pg_reload_conf()` and check the server log
   and `pg_conf_load_time()` for acceptance. A true return only signals
   delivery. Immediately verify fresh local peer and Alloy access and all
   previously enrolled operator, plugin and application logins. New logins
   without credentials must still fail. Keep workloads paused. Complete
   approved credential enrollment, then verify each new login over TLS,
   denial of cross-database, non-TLS and unlisted sources, and all enabled
   observer restrictions before accepting the change.
4. On any failure restore the original file atomically, validate again,
   reload and repeat the previous fresh connection checks. Stop new intake.
   Reload does not disconnect sessions. Inventory unexpected sessions and
   escalate before terminating any. Do not drop objects or reset passwords.

[observer]: ../README.md#enroll-the-talos-schema-observer
