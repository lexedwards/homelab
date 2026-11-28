# Reverse Proxy Route Publisher

Upload a service-owned declaration to its assigned key in the versioned RustFS
route bucket. This module does not provision credentials, create DNS records,
or activate routes.

Use the [proxy bootstrap scope] to configure the caller's `hashicorp/aws`
provider for the published RustFS HTTPS endpoint and region, with path-style
S3 enabled. The proxy bootstrap root pins the provider version. Inject only the
publisher's exact-key credential through the AWS environment variables;
do not apply under the RustFS administrator identity.

```hcl
module "route" {
  source           = "../../modules/reverse-proxy-route"
  bucket           = var.proxy_route_bucket
  object_key       = var.proxy_route_key
  declaration_file = var.proxy_route_file
}
```

Keep the small JSON file in protected, untracked operator storage. Use the
proxy's route schema and never put credentials or raw Nginx directives in
the file. The module checks that the source is JSON; the proxy validates route
semantics at activation. The file body is uploaded from disk, not passed as an
OpenTofu `content` value. The path, checksum and object identifiers remain in
protected state.

Keep the declaration file unchanged between review and apply. Use the
`release` output to pass the exact object version and expected SHA-256 to the
operator for approval. The digest describes the local source, not an S3
response header. Download the named version and check the bytes against that
digest before activation. A missing version ID fails publication.

Publish `{"withdrawn":true}` as a new version to remove a route from the next
release. Do not destroy or replace the resource: the provider may purge its
history when a versioned object is destroyed. Rescope or revoke the publisher
separately and use an explicitly reviewed state-only retirement if needed.

[proxy bootstrap scope]: ../../services/reverse-proxy/README.md#route-storage
