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
