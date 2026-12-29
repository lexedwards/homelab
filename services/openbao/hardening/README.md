# OpenBao Hardening

This administrative root owns the shared `approle` and `userpass` authentication
mounts and the `openbao-administrator` ACL policy. The [init root] remains independent
of OpenBao API availability. Consumer services own their policies and roles;
[accounts] owns identities without another service owner.

## Prepare

Use OpenTofu 1.11+ and the published init-root HTTPS endpoint, never its private
state. Migrate any former `authorization/` state using the [layout migration]
**before** initializing this directory. Existing AppRole ownership is preserved.

```bash
cp terraform.tfvars.example terraform.tfvars
tofu init -lockfile=readonly
make validate
```

Provider initialization and validation do not configure the server. An API
plan/apply requires a separately authorized, initialized, unsealed server.

## First Administrative Bootstrap

Only this initial stage uses the original root token. In a private terminal,
disable shell tracing and OpenTofu/provider HTTP debug logging. Prefer a second
person observing the root-token session. Do not copy tokens into arguments,
tfvars, plans, cloud-init, logs or issue discussions.

After explicit authorization, authenticate interactively and bridge the cached
CLI token to the provider's native environment channel:

```bash
set +x
unset BAO_TOKEN VAULT_TOKEN
export BAO_ADDR='<published-verified-https-origin>'
bao login -no-print
export VAULT_TOKEN="$(bao print token)"
```

The login prompts for the root token. The token helper caches it;
`bao login` does **not** export `VAULT_TOKEN`. `bao print token` is captured here,
not printed to the terminal. Keep the original root token in its protected
bootstrap custody until explicit revocation. Record its accessor privately for
the later identity check, not in OpenTofu or Git:

```bash
umask 077
bao token lookup -field=accessor > /protected/initial-root.accessor
```

Inspect ownership before creating mounts or policies. If an object already exists
outside the migrated state, stop for an explicit adoption decision and protected
state backup; do not disable a mount or force policy overwrite. An authorized
adoption uses native import into this sole owner, for example:

```bash
tofu import vault_auth_backend.approle approle
```

Do not import an object already present in the migrated state. Then generate and
inspect a fresh saved plan from canonical `main` using this root's own state:

```bash
tofu plan -out=hardening.tfplan
tofu show hardening.tfplan
tofu apply hardening.tfplan
```

Apply only that unchanged, reviewed plan. Keep `VAULT_TOKEN` valid and privileged
through both plan and saved-plan apply; it is not recovered from the saved plan.
`skip_child_token = true` prevents automatic provider child-token issuance.
Remove obsolete `TF_VAR_configuration_token` injection from operator setup.

Publish `approle_mount`, `userpass_mount` and `administrator_policy` outputs to
their consumers explicitly, without granting access to this state. These names
are not credentials. Continue with the [accounts bootstrap][accounts] to establish
and verify non-root administration, then explicitly revoke the original root.

## Ongoing Administration

After bootstrap, authenticate using the named personal userpass account and
export its cached token as described in [accounts]. Do not generate root tokens
for routine hardening plans/applies. The administrator can manage auth methods,
secret-engine mounts, ACL policies, identities and auth/token roles. The policy
does not directly grant secret-value reads, Raft recovery, seal/unseal or
generate-root access. An ACL author can grant more privileges: this is a trusted
administrative identity, not a hostile-administrator security boundary.

Mounts and policy are destruction-guarded while their declarations remain.
Disabling a mount can revoke consumer leases; removing the policy can lock out
administrators. These guards do not protect against direct API writes or deleting
declarations. Preserve independent unseal custody and emergency recovery access.

### Check database names before enrollment

Use the existing administrator to check for name conflicts in the shared
database engine. Inspect the results privately:

```bash
bao list database/config
bao list database/roles
bao list database/static-roles
```

These grants list connection, dynamic role and static role names only.
They do not grant access to definitions, issued credentials or rotation.
Stop if a name is in use or a request is denied. Confirm the mount and
permissions before treating an empty list as evidence of an unused name.
The disposable `identity-metadata-check` also verifies these boundaries.

### Delegate one PostgreSQL enrollment

Leave `database_enrollment` null outside an approved window. To prepare
one service, set `service` to its PostgreSQL login and `host` to the
verified certificate hostname in protected inputs. Confirm the connection,
static role and `database-<service>-enroll` policy names are unused.
Check the plugin login and grants with the database operator first.

Review the saved plan. Expect one separate policy and no change to the
administrator. Applying it issues no token and changes no password.
Never attach this policy to a standing login. It permits changes to an
existing connection and static role as well as first enrollment.

After separate authorization, the trusted administrator can issue a
nonrenewable child for that policy alone. Keep the token in a protected
session. With tracing disabled, capture the result rather than displaying it:

```bash
child=$(bao token create -policy="database-${service}-enroll" \
  -no-default-policy -renewable=false -ttl=900s -explicit-max-ttl=900s -field=token)
```

Stop on issuance failure. With `BAO_TOKEN="$child"`, check `bao token lookup`
privately. Require just the enrollment policy, no orphan or renewal, an
explicit maximum of 900 seconds and a positive TTL no greater than that.
Use that child for the approved enrollment only. Submit secrets over
protected stdin, never as command arguments. The permitted requests are:

- `database/config/<service>`: supply `plugin_name=postgresql-database-plugin`,
  `username=openbao_<service>`, `password`, `allowed_roles=<service>` as a
  single string, `password_authentication=scram-sha-256` and `connection_url`
  exactly `postgresql://{{username}}:{{password}}@<host>:5432/postgres?sslmode=verify-full`.
  Leave connection verification enabled.
- `database/rotate-root/<service>`: retire the temporary plugin password.
- `database/static-roles/<service>`: supply `db_name` and `username` equal
  to the service and the approved `rotation_period`. Creation changes the
  application password immediately.
- `database/rotate-role/<service>`: rotate the application password only
  during an approved rotation exercise.

The child cannot read credentials, delete configuration or issue tokens.
Treat rotation as disruptive. If a write has an uncertain outcome, stop
and reconcile with the database owner before retrying. Revoke the child
with `BAO_TOKEN="$child" bao token revoke -self`, then `unset child`.
Restore the null input and review a plan to remove just the temporary
policy. Removing the policy does not undo database changes.

### Exact identity-metadata management

`identity_metadata_paths` defaults to an empty set and leaves the base policy
unchanged. An approved exact KV-v2 Kubernetes identity metadata record can be added
through private inputs to grant only `create`, `read` and `update` on that record. This lets
the owning consumer root manage CAS-required metadata without granting the
administrator direct secret-value reads or metadata deletion. OpenBao requires
`create` for the first metadata write when the record is absent; `update` alone
only manages existing records. Wildcards, data
paths and unrelated metadata records are rejected.

Review and apply this policy change from canonical `main` using the hardening
root's existing state, before resuming the consumer's deployment. Keep unrelated
grants in the private set; adding one record must not drop another approved entry.
Removing a grant revokes that metadata-management access but does not delete the
record or change its CAS setting. This remains a trusted administrative identity:
it already controls ACL policies and can deliberately grant further authority.

`make identity-metadata-check BAO_BINARY=<reviewed-local-binary>` renders both
default and exact-record policies, then exercises them against disposable OpenBao
over verified local TLS in an isolated network namespace. It checks default
denial, allowed metadata creation/read/update, denied deletion, denied other-record/value
access and grant removal. Use a reviewed OpenBao 2.7.2 binary and enabled user
namespaces. No production credentials or API are used.

[init root]: ../init/README.md
[accounts]: ../accounts/README.md
[layout migration]: ../README.md#preserve-existing-local-state
