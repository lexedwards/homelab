# Reverse Proxy

The reverse proxy will serve private HTTPS routes on a dedicated VM. This
directory currently contains local qualification checks. It does not define
or operate the live proxy.

## Runtime Qualification

From the repository root:

```bash
make -C services/reverse-proxy test-runtime
```

Run this on Linux x86-64 with local rootless Podman and OpenSSL. The check
downloads public build inputs, then runs the fixture in a disposable Podman
pod with no external network or published ports. The test generates its own
certificate and local bouncer credential. On failure it reports the failed
check and the last container messages. It removes the pod and scratch files
on exit; Podman can retain image build layers.

The fixture uses upstream Debian Nginx and its matching OTel package.
It builds only the Lua and NDK modules against the same Nginx source version.
The image runs CrowdSec's separate Nginx bouncer without the unattended
installer. Versions, digests, and release checksums are in the fixture.

| Check | Evidence |
| --- | --- |
| HTTPS round trip | Certificate verification, HTTP/2, gzip for text but not media, and W3C trace context at the backend. |
| Request and response bodies | Buffered upload, an HTTP/2 upload without Content-Length, the Nginx body limit, and delivery of the first streaming chunk before the response ends. |
| CrowdSec | Local Nginx parsing, a synthetic AppSec marker, and an explicit IP decision that takes effect and can be removed. |
| OTLP | A separate loopback receiver sees a matching request trace and access log, classified security and error events, and Nginx, request latency, and CrowdSec metrics. |
| Component failure | When CrowdSec stops, the tested passthrough policy preserves service and exports a degradation event. A synthetic query value present in the raw error log does not reach the receiver. |

The AppSec fixture uses a harmless marker, not the full production ruleset.
The test body sizes and passthrough behavior are observations, not production
policy. A successful upload without Content-Length does not prove AppSec
inspected its body. Keep raw logs private. The fixture exports classified
errors rather than forwarding raw request text.

The next slices must qualify native package installation and upgrades,
real application protocols and buffering, the approved AppSec rules and
failure policy, and authenticated Warehouse ingestion. A separate local
prototype proved stock-package HTTP/3 transport; it did not test AppSec or
telemetry over that protocol. This fixture does not select HTTP/3 for launch.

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
