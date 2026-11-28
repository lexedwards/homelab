# Reverse Proxy

The managed reverse proxy will serve private HTTPS routes. The bootstrap root
defines route storage, not the proxy VM or live routes. Services publish their
own declarations; publishing does not activate them. See the [ownership decision].

## Route Storage

The `bootstrap/` root owns a dedicated versioned RustFS bucket and exports
the scopes for issuing credentials. It does not create keys or enroll secret
values. It has no dependency on the proxy VM or other OpenTofu state.
RustFS must already support SSE-S3 (`AES256`) through its existing KMS or
server-side encryption key. Confirm encrypted writes before issuing live
publisher credentials.

1. Copy `bootstrap/terraform.tfvars.example` to
   `bootstrap/terraform.tfvars`. Supply the published RustFS HTTPS origin,
   a private bucket name, and the assigned route IDs. An empty route ID set
   creates storage without granting any publisher scopes.
2. Run `make -C bootstrap init` and `make -C bootstrap validate` from this
   directory.
3. For a separately authorised deployment, inject the RustFS administrative
   credential through `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY`. Use
   `AWS_CA_BUNDLE` when the endpoint requires a private CA. Keep TLS
   verification enabled.
4. From canonical `main`, run `make -C bootstrap plan`, review the saved plan,
   then run `make -C bootstrap apply` with the reviewed file. Do not adopt
   existing buckets implicitly. Back up state securely.

Export `tofu output -json publishers` and `tofu output -json reader` from
`bootstrap/` into protected files. Use the RustFS operator interface to
issue separate credentials with the exact exported policies, not the
administrator's inherited policy. Confirm that anonymous reads, cross-key
writes and publisher deletions are denied. The future VM receives the
reader credential through its own OpenBao enrollment; no administrative
credential belongs on the proxy.

## Publication and Retention

Give each service its assigned scope. Use the [route publisher module] in
the service's own OpenTofu root or publication stage. A publisher keeps a
stable object key and updates it with new versions. To withdraw a route, publish
a withdrawal and approve it for activation. Removing a route ID here does not
revoke an existing credential; revoke it separately after the withdrawal.

The bucket has no expiry rule. Keep approved and previous release versions
available for rollback and VM recovery. Do not delete or replace the bucket
or disable versioning as part of routine maintenance. Keep approved version
selections off the VM.

[ownership decision]: ../../docs/adrs/018-proxy-route-publication.md
[route publisher module]: ../../modules/reverse-proxy-route/README.md
