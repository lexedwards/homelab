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
with Lua and OpenTelemetry. Before provisioning, make the reviewed
`homelab-crowdsec`, `homelab-nginx-lua`, and `otelcol-contrib` packages
available from the approved [signed runtime APT repository]. Cloud-init
installs the pinned packages, writes the collector endpoint, and starts
telemetry. The repository does not provision or publish to that APT
repository. Nginx still waits for a certificate; CrowdSec and the OpenBao
reader still require initial enrollment.

The repository URL and Warehouse OTLP authority are non-secret inputs.
They are rendered in cloud-init and can be present in protected OpenTofu
state. Supply them in local tfvars, not in Git. Keep credentials out of
both inputs.

The Nginx unit uses the managed TLS config, not the package's default site.
Review package and module compatibility together before changing the pin. Stop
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

## CrowdSec

Use the [CrowdSec engine and Hub runbook] to install and enroll the local
engine after TLS is ready. Then install the matching [Nginx Lua package]
and enroll the bouncer before activating any application route. Use verified
SSH and keep the management path independent of the proxy.

1. On an existing guest, install the reviewed Nginx configuration and
   security files at the paths declared in `infrastructure/cloud-init.tf`.
   Do not replay cloud-init. Use an approved maintenance window to bring the
   engine, bouncer package and Nginx configuration to the same revision.
2. Once the local engine is running, enroll one bouncer from a root Bash
   shell. This command refuses to replace an existing identity:

   ```bash
   (
     set +x
     set -euo pipefail
     umask 077
     cd /etc/reverse-proxy/security/available
     test ! -e bouncer.conf.local && test ! -L bouncer.conf.local
     key="$(cscli bouncers add reverse-proxy-nginx -o raw)"
     [[ $key =~ ^[a-zA-Z0-9+/]{43}$ ]]
     ( set -o noclobber; printf 'API_KEY=%s\n' "$key" > bouncer.conf.local )
     unset key
     touch enrolled.conf
   )
   ```

   Keep `bouncer.conf.local` root-only. Preserve it with the matching
   CrowdSec database. If enrollment fails after registration, inspect the
   bouncer record and file privately before retrying. Do not overwrite an
   existing identity or publish the bouncer key.
3. Select the policy and reload Nginx while holding the configuration lock.
   Do this before activating the first application route:

   ```bash
   (
     set -euo pipefail
     umask 077
     flock -x 9
     cd /etc/reverse-proxy/security
     ln -sT available active
     if ! nginx -t -c /etc/reverse-proxy/nginx.conf ||
        ! systemctl reload nginx.service; then
       unlink active
       exit 1
     fi
   ) 9>/run/lock/reverse-proxy-config.lock
   ```

   Check the Nginx journal and test the reserved HTTPS probe before
   activating any route. A valid configuration test does not prove that
   an Nginx worker can reach AppSec or LAPI. If protected routes already
   exist, do not remove the active policy as a recovery shortcut: keep
   traffic on the last verified protected release or reverse the cutover.

Every activated route inherits the shared policy and its 1 MiB request
limit. A route cannot load without the enrollment marker and access hook,
and cannot proxy if the inspection handler was not initialized. Nginx
rejects larger bodies with `413`. It uses the connection
address for IP decisions, not a client-supplied forwarded header. An IP
ban or AppSec block returns `403`. A protected request without a usable
IP decision or AppSec verdict returns `503` and does not reach the
backend. The access log distinguishes `ip_ban`, `appsec_block`,
`lapi_unavailable`, and `appsec_unavailable` from application errors.
Test the policy on both HTTP/1.1 and HTTP/2 before migrating traffic.

## Telemetry

Use the [telemetry collector] runbook to forward trace and access log
signals to the private Observability Warehouse. Local receipt alone does
not establish Warehouse acceptance.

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
writes and publisher deletions are denied. The proxy uses its own OpenBao
enrollment to retrieve the reader credential. No administrative credential
belongs on the proxy.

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

## Enroll the RustFS Reader

The `access/` root declares an AppRole that can read one KV-v2 record and
revoke its own short-lived session. OpenBao owns the mount. The proxy owns
neither the mount nor other services' access policies.

1. Prepare `access/terraform.tfvars` from the example. Run `make -C access init`
   and `make -C access validate`. With separate authorization, inject the
   OpenBao administrative credential through the exported `VAULT_TOKEN`.
   Use `make -C access plan` and `make -C access apply` from canonical `main`;
   these refuse to run without the token rather than using a token cache.
2. Use the protected `tofu output -json value_enrollment` contract and the
   [bounded value writer] to enroll the dedicated RustFS reader's
   `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY` fields. This does not grant
   publisher or bucket administration rights. No secret value enters
   OpenTofu.
3. Confirm the guest trusts the published OpenBao HTTPS endpoint through
   a network path independent of the proxy. Supply the unchanged `reader`
   output as `openbao_reader` in the infrastructure root. Set
   `enrollment_known_hosts_file` to the independently verified SSH pin
   or host CA file. With no verified pin before provisioning, leave both
   inputs unset until first contact, then review an enrollment-only plan.
   On an existing guest provisioned before the hook was added, update
   `/usr/local/sbin/reverse-proxy-reader` from the reviewed
   `infrastructure/scripts/route-reader.py` over verified SSH in a separately
   approved maintenance step. Install it as root with mode `0755` and
   confirm that `reverse-proxy-reader --help` lists `configure` and `check`
   before applying the hook. Leave `openbao.json` and `reader-identity.json`
   untouched. Do not rerun cloud-init or replace the VM to update the command.
   Stop if the enrollment-only plan proposes a VM change.
4. For the authorized enrollment apply, supply a token with only the
   `reader_issuer_policy` via ephemeral `TF_VAR_openbao_issuer_token`.
   Use the default SSH identities or the operator's SSH agent for guest
   authentication; the hook does not use SSH config aliases.
   The hook waits for cloud-init over verified SSH, then sends the reader
   metadata. If no local identity exists, it sends a short-lived wrapping
   token over SSH. The guest verifies the issuer and tests that it can
   fetch the RustFS reader value before keeping the root-only identity.
   A matching identity is reused; the hook does not replace it.
5. Check that enrollment succeeded before activating routes. A failed
   hook does not replace the VM. Inspect any partial enrollment privately,
   revoke an unused SecretID if needed, and retry the hook with
   `enrollment_revision`. Rotate a working identity in a separate approved
   operation. Updating the RustFS secret value does not require a new
   identity. The hook does not start services or activate routes.

## Activate a Route Release

Activation updates the running Nginx configuration. It does not apply the
VM root, rerun cloud-init, issue a certificate, or change DNS. Enable and
qualify CrowdSec before migrating production traffic.

1. Keep a root-owned, private `/etc/reverse-proxy/storage.json` with
   `endpoint`, `bucket`, and `region` from the proxy bootstrap `reader`
   output. Trust the storage endpoint's issuer through the guest's CA store.
   Do not put credentials in this file.
2. Inspect the route declarations and record the exact `release` output
   from each service you intend to include. Build a protected JSON file with
   a single `objects` array containing those output objects. Each object
   has `object_key`, `version_id`, and `expected_sha256`. The list replaces
   the **entire current set**, not just the entries that changed.
3. On the guest, activate the approved selection:

   ```bash
   sudo reverse-proxy-activate '<approved-release-file>'
   ```

   The command retrieves the version-only reader credential from OpenBao
   on demand and uses a private temporary file under `/run`. It fetches
   the selected versions, confirms their SHA-256, rejects conflicting
   hostnames, and validates the full candidate before changing the live
   selection. It then reloads, checks the new config is serving, and probes
   each route. A failed post-reload check restores the previous selection
   and verifies its reload.
4. Verify the new hostname from an approved client before publishing its
   service-owned DNS alias. A release marker proves the Nginx config loaded;
   it does not replace client acceptance.

The declaration requires `hostname` (one label below the installed wildcard)
and `backend` (an approved HTTP or HTTPS origin). Optional fields are
`probe_path`, `probe_status`, and `websocket`. The default probe is a GET to `/`
expecting HTTP `200`. Use a simple path and a success or redirect status.
The proxy terminates client HTTPS with the wildcard certificate. An
approved private application backend can use HTTP; that leg is not
encrypted. Restrict it to the intended proxy-to-backend network path.
HTTPS backends require a certificate DNS name and a trusted chain.
Never approve arbitrary backend origins or put tokens in probes. No route
accepts raw Nginx directives or overrides shared policy in this format.
An explicit `{"withdrawn":true}` declaration omits that site from the
selected release.

Set `"websocket": true` only for an approved route that needs WebSockets.
The default is `false`. Nginx accepts WebSocket upgrades over HTTP/1.1 only.
CrowdSec checks the handshake before it reaches the backend: an enforced block
returns `403`, and unavailable or invalid inspection returns `503`. CrowdSec
does not inspect messages after the upgrade. The application must authorize
those messages.
The activation probe remains a normal HTTPS GET; verify the handshake and
message exchange from an approved client before switching traffic.

On an existing guest, install the matching shared Nginx configuration and
route activator before activating a release that opts in. To stop new
upgrades, activate an approved version without the opt-in. Existing
connections can remain open through a graceful reload.

Keep the prior approved selection for recovery. If RustFS or OpenBao is
unavailable, the VM continues serving its local release. A failure to confirm
rollback requires operator intervention. After a VM loss or abrupt interruption,
inspect the selected release before serving traffic and reapply a reviewed
selection as needed.

[ownership decision]: ../../docs/adrs/018-proxy-route-publication.md
[route publisher module]: ../../modules/reverse-proxy-route/README.md
[bounded value writer]: ../../modules/openbao-deployment-access/README.md
[CrowdSec engine and Hub runbook]: packages/crowdsec/README.md
[Nginx Lua package]: packages/nginx-lua/README.md
[telemetry collector]: telemetry/README.md
[signed runtime APT repository]: packages/README.md
