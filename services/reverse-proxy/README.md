# Reverse Proxy

The managed reverse proxy will serve private HTTPS routes. `bootstrap/` owns
versioned route storage. `infrastructure/` owns the Nginx VM and certificate
bootstrap. Services publish their own declarations; publishing does not
activate them. See the [ownership decision].

## Provision the VM

Confirm the reviewed Debian 13 amd64 template, target node capacity, bridge,
datastores, unique VM ID, DHCP reservation, and firewall paths privately.
Allow only the approved management, private HTTPS, and dependency paths.
This root does not change the firewall or DNS. It creates no public ingress.

1. Copy `infrastructure/terraform.tfvars.example` to the ignored
   `infrastructure/terraform.tfvars` and supply the approved inputs.
2. Run `make -C infrastructure init` and `make -C infrastructure validate`
   from this directory.
3. For a separately authorised deployment from canonical `main`, supply the
   provider's `PROXMOX_VE_API_TOKEN` and `PROXMOX_VE_SSH_PRIVATE_KEY` outside
   the configuration. Run `make -C infrastructure plan`, review the saved
   plan, then apply that unchanged plan with `make -C infrastructure apply`.
4. Verify `cloud-init status --wait`, the reserved address, and key-only SSH
   over the approved management path. Nginx waits for a managed certificate;
   an inactive Nginx service before enrollment is expected.

The VM uses the signed Nginx stable APT repository and the version qualified
for later Lua and OpenTelemetry integration. The systemd unit and package
helper use the managed TLS config, not the package's default site. Review
package and module compatibility together before changing the pin. Stop
Nginx for a planned package upgrade; do not let the package's legacy helper
replace the running master. Do not run cloud-init again on an initialized
guest to change this pin, a route, or a credential.

## Enroll and Verify Wildcard TLS

Use verified SSH. Keep the Certbot state, account key, certificate
generations, and Cloudflare credential under protected custody. No private
key or token belongs in this repository, OpenTofu state, cloud-init, or
shell arguments.

1. Supply one approved wildcard in the root-owned
   `/etc/reverse-proxy/tls/wildcard` file. Create the directory with mode
   `0700` and the file with mode `0600`. The wildcard covers one DNS label
   below its suffix, not the apex or deeper names. Reserve the first label
   `reverse-proxy-health` for this proxy's TLS probe.
2. Enroll a least-privilege Cloudflare DNS token for the approved zone in
   `/etc/reverse-proxy/tls/cloudflare.ini` with mode `0600`. Its single
   setting is `dns_cloudflare_api_token = <token>`. The token needs DNS
   edit for the zone and the plugin's required zone discovery access.
3. After separate approval for external DNS challenge writes, issue the
   certificate from the guest:

   ```bash
   sudo certbot certonly --non-interactive --agree-tos \
     --email '<operator-email>' --cert-name reverse-proxy \
     --dns-cloudflare \
     --dns-cloudflare-credentials /etc/reverse-proxy/tls/cloudflare.ini \
     --deploy-hook /usr/local/lib/reverse-proxy/deploy-certificate.sh \
     -d '<approved-wildcard>'
   ```

4. Start Nginx and enable Certbot renewal under the approved deployment:

   ```bash
   sudo systemctl start nginx.service
   sudo systemctl enable --now certbot.timer
   ```

5. From an approved client, request the reserved probe hostname using a
   controlled address override before changing any DNS records:

   ```bash
   curl --fail --resolve '<probe-host>:<https-port>:<proxy-address>' \
     --output /dev/null --write-out '%{http_code}\n' 'https://<probe-host>/'
   ```

   Expect trusted TLS and HTTP `204`. An unconfigured SNI name is rejected.
   This proves the probe, not a migrated application route.

On renewal, the hook verifies the chain, wildcard scope, and key pairing.
It tests the staged Nginx config before changing the certificate link. For
an active service it reloads and checks the certificate served by the probe.
If that check fails, the hook restores the previous link and reloads it.
The hook never starts an inactive Nginx service.

The daily `reverse-proxy-certificate-expiry.timer` checks that the installed
certificate has more than fourteen days left. Review its unit and Certbot logs
for failures. Run an authorised Certbot renewal dry run with deploy hooks to
test staging DNS authentication and hook execution. This uses the current
production certificate, so it does not prove a changed production leaf.
Verify a separate approved renewal changes the served leaf and preserves the
Nginx master process. Retain the previous generation for rollback and the
account state for replacement. Do not delete a generation while a live or
rollback config references it.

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
writes and publisher deletions are denied. The proxy must receive the reader
credential through its own OpenBao enrollment before enabling route
activation. No administrative credential belongs on the proxy.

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

## Activate a Route Release

Activation updates the running Nginx configuration. It does not apply the
VM root, rerun cloud-init, issue a certificate, or change DNS. Qualify only
synthetic routes until CrowdSec and the approved failure policy are enabled.

1. Keep a root-owned, private `/etc/reverse-proxy/storage.json` with
   `endpoint`, `bucket`, and `region` from the proxy bootstrap `reader`
   output. Trust the storage endpoint's issuer through the guest's CA store.
   Do not put credentials in this file.
2. For initial isolated qualification, stage the dedicated RustFS **reader**
   credential as an AWS `[default]` shared credentials file at
   `/run/reverse-proxy/s3.credentials`. The directory and file must be
   root-owned and private. This is temporary, not the OpenBao enrollment
   procedure. Never supply the publisher or administrator credential.
3. Inspect the route declarations and record the exact `release` output
   from each service you intend to include. Build a protected JSON file with
   a single `objects` array containing those output objects. Each object
   has `object_key`, `version_id`, and `expected_sha256`. The list replaces
   the **entire current set**, not just the entries that changed.
4. On the guest, activate the approved selection:

   ```bash
   sudo reverse-proxy-activate '<approved-release-file>'
   ```

   The command fetches the selected versions and confirms their SHA-256,
   rejects conflicting hostnames, and validates the full candidate with
   Nginx before changing the live selection. It then reloads, verifies that
   the new config is serving, and probes each route. A failed post-reload
   check restores the previous selection and verifies its reload. Remove
   manually staged credentials after qualification.
5. Verify the new hostname from an approved client before publishing its
   service-owned DNS alias. A release marker proves the Nginx config loaded;
   it does not replace client acceptance.

The initial declaration format supports `hostname` (one label below the
installed wildcard), `backend` (an approved HTTP or HTTPS origin), and
optional `probe_path` and `probe_status`. The default probe is a GET to `/`
expecting HTTP `200`. Use a simple path and a success or redirect status.
HTTPS backends require a certificate DNS name and a trusted chain. Never
approve arbitrary backend origins or put tokens in probes. No route accepts
raw Nginx directives or overrides shared policy in this format. An explicit
`{"withdrawn":true}` declaration omits that site from the selected release.

Keep the prior approved selection for recovery. If RustFS is unavailable,
the VM continues serving its local release. A failure to confirm rollback
requires operator intervention. After a VM loss or abrupt interruption,
inspect the selected release before serving traffic and reapply a reviewed
selection as needed.

[ownership decision]: ../../docs/adrs/018-proxy-route-publication.md
[route publisher module]: ../../modules/reverse-proxy-route/README.md
