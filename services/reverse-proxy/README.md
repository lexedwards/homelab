# Reverse Proxy

The reverse proxy will serve private HTTPS routes on a dedicated VM. This
directory currently qualifies part of the route deployment contract. It does
not define or operate the live proxy.

## Route Storage Qualification

From the repository root:

```bash
make -C services/reverse-proxy validate
make -C services/reverse-proxy test-route-storage
```

The integration check needs rootless Podman, OpenTofu, AWS CLI v2, `curl`, `jq`,
and OpenSSL. It downloads a pinned RustFS image and signed AWS provider, creates
one temporary container with a loopback listener and fixture-only credentials,
and removes the container and local state on exit. It does not use homelab
endpoints or operator credentials.

The check uses a service-owned `aws_s3_object` with `source` and `source_hash`
to publish a route, update it, and publish a withdrawal. It compares the bytes
read by version ID, checks scoped permissions, and confirms that earlier
versions remain readable.

## Route Publication Contract

Use one stable, assigned object key per publisher in a private, versioned
bucket. The AWS provider needs `s3:GetObject`, `s3:GetObjectTagging`, and
`s3:PutObject` on that key. The proxy can fetch selected versions with
`s3:GetObjectVersion` on the route prefix without publisher, list, or delete
access.

Withdraw a route by publishing a new withdrawal declaration and approving it
for activation. Do not destroy the object resource as part of route withdrawal.
The pinned AWS provider tries to delete all versions of a versioned object when
destroying it. Deny deletion and version purge to publishers so an accidental
destroy cannot erase rollback history. Bucket retirement and history retention
remain separate, authorised operations.

Publication does not activate a route. Rendering, validation, reload, and
release rollback are proxy-owned and are outside this storage check.
