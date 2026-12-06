# Private Kubernetes Gateway

The Kubernetes runtime owns the Envoy Gateway controller and its extension
CRDs. The existing Gateway API CRDs keep their current owner. Cilium remains the
CNI, policy engine, and owner of private IP allocation and L2 announcements.
This setup does not add MetalLB or a service mesh.

## Prepare the controller

`runtime/envoy_gateway` is optional. Enabling it creates the restricted
controller namespace, applies only the pinned Envoy extension CRDs, then
installs the controller through the native RKE2 Helm controller. The
controller and its internal certificate job select workers. This stage
creates no Gateway, route, external Service, or application certificate.
It does not change Cilium or the RKE2 API endpoint.

1. Confirm the cluster's existing Gateway API bundle and ownership. The
   controller pin was checked with Gateway API v1.6.3. Keep the existing
   standard CRDs and admission policies under their current owner. Before
   installing, check for existing Envoy CRDs, controller releases, or the
   controller namespace. Stop on a conflict instead of adopting them.
2. Pull both official OCI releases into a protected directory:

   ```bash
   helm pull oci://docker.io/envoyproxy/gateway-helm \
     --version v1.10.0 --destination '<protected-directory>'
   helm pull oci://docker.io/envoyproxy/gateway-crds-helm \
     --version v1.10.0 --destination '<protected-directory>'
   ```

3. Run local validation from `services/kubernetes/runtime`:

   ```bash
   make validate
   make envoy-gateway-validate \
     ENVOY_CONTROLLER_CHART='<absolute-controller-archive-path>' \
     ENVOY_CRDS_CHART='<absolute-crd-archive-path>'
   ```

   Chart validation requires Helm, Python 3 with PyYAML, and `jq`. It uses
   the pinned checksums, confirms the exact Envoy CRD inventory, and rejects
   a controller render that replaces shared CRDs or creates an external
   endpoint. It does not contact the cluster.

4. For a separately authorised apply, use the canonical `main` runtime
   root and its existing state. Add the absolute chart paths to the ignored
   `envoy_gateway` inputs and supply the verified `cluster_api` connection.
   Inspect a fresh saved plan. Expect the Envoy namespace, extension CRDs,
   and native `HelmChart`. If `observability` is enabled, also expect an Alloy
   chart update and a collector egress policy for controller metrics. Reject
   changes to shared Gateway API resources or unrelated platform features.
5. Immediately before each initial or recovery controller apply, use the
   same verified cluster connection to confirm all three conditions:

   - No `HelmChartConfig` named `envoy-gateway` exists in `kube-system`.
     RKE2 can merge its values into the release without showing them in
     the saved plan. If the plan updates `observability`, also check that
     no `HelmChartConfig` with that name exists in `kube-system`.
   - No `GatewayClass` uses the pinned controller name
     `gateway.envoyproxy.io/gatewayclass-controller`. A matching class could
     let the controller activate an existing Gateway and create a load balancer.
   - The `referencegrants.gateway.networking.k8s.io` CRD is Established,
     belongs to the qualified Gateway API bundle (`v1.6.3`), and serves
     `v1beta1`. Envoy requires that version at startup.

   Stop if any condition fails or cannot be verified. Apply only the unchanged
   saved plan after these checks pass.
6. Verify that the extension CRDs are Established, the RKE2 Helm release
   succeeded, and the controller Deployment is Available. Confirm the
   controller has no external Service or Gateway listener before proceeding.
   With observability enabled, confirm Alloy's controller target is healthy
   and the warehouse receives `up{job="integrations/envoy-gateway"}` and
   controller metrics. Pod logs and events use the existing collection path.
   Proxy and request metrics need their own scrape when a listener is added.

## Publish a private listener

Address publication and listener setup follow controller acceptance. Use the
[Cilium exposure procedure][exposure] for an approved reserved address and
verify that Cilium advertises it on the intended subnet. Enabling L2 can roll
the Cilium agents. Roll it out separately from the controller install.

### Qualify HTTP routing

The runtime owns the `envoy-private` GatewayClass and the Gateway and EnvoyProxy
named `private` in `envoy-gateway-system`. The `private_gateway` input enables
a temporary HTTP listener on port 8080. It only accepts HTTPRoutes from the
`gateway-qualification` namespace. It does not allow application routes or
enable public forwarding, TLS, DNS changes, or an additional proxy scrape.

1. Confirm the reserved address is outside DHCP and has no conflicting lease
   or static assignment. Follow the separately authorised [Cilium rollout][exposure].
   Confirm that L2 is enabled on the replacement agents and the selected
   pool and worker-only announcement policy are active. The runtime reads these
   existing objects; it does not change the Cilium chart, devices, or pools.
2. Check that the GatewayClass name has no existing owner or referencing
   Gateway. Check the Gateway and EnvoyProxy names and both fixture namespaces
   for collisions. Stop instead of adopting existing objects.
3. Set the pool label value and reserved address in the ignored runtime inputs.
   Review the saved plan: it should add only the GatewayClass, EnvoyProxy and
   Gateway. Apply the unchanged plan only after authorisation. Verify the
   generated Service requests the exact IP, uses `io.cilium/l2-announcer` and
   `externalTrafficPolicy: Cluster`, and allocates no NodePorts.
4. After authorisation, server-side dry-run and create the two restricted
   [fixture namespaces][fixture-namespaces]. Kubernetes must persist them
   before it can dry-run the namespaced [qualification fixture][fixture].
   Dry-run that fixture before applying it. Confirm the allowed route is
   accepted with resolved references and the denied route reports
   `NotAllowedByListeners`. Verify that the backend has a ready endpoint and
   only the Envoy proxy can reach it.
5. From an on-link client on the selected VLAN, check the Service's assigned IP,
   L2 lease and neighbour entry. Request `http://gateway-check.invalid:8080/`
   with `curl --resolve` pointed at the reserved IP. Expect `gateway-qualification`.
   The `gateway-denied.invalid` hostname must return no matching route, not a
   redirect. Remove the owned fixtures and the temporary HTTP listener after
   qualification.

### Qualify private HTTPS

1. Complete [staging issuance][staging]. Confirm that the reserved IP is still
   free and that the Gateway objects, fixture namespaces, and test DNS record
   have no conflicting owner.
2. With approval for public Certificate Transparency disclosure, set
   `gateway_https_qualification.zone` in the runtime inputs. Apply a separate
   saved plan that creates only the production `Issuer` and `Certificate` for
   `gateway-check` in that zone. Immediately before first apply, check
   `envoy-gateway-system` for the `gateway-cloudflare-production` Issuer, the
   `gateway-check-production` Certificate, and the `gateway-cloudflare-production-account`
   and `gateway-check-production-tls` Secrets. Check Secret names only.
   The plan does not show Secret reuse by cert-manager. Stop on a conflict
   instead of adopting or deleting a resource. Wait for the Certificate to be
   Ready. Verify its exact SAN and [public trust chain][certificates] without
   reading its private key.
   Confirm that the public challenge TXT disappeared.
3. Set `private_gateway.https_qualification = true` with the reserved pool and
   address. Apply a saved plan that adds only the GatewayClass, EnvoyProxy and
   Gateway. The listener checks that the exact Certificate is already Ready,
   then terminates HTTPS on port 443. It replaces the HTTP pilot listener and
   accepts routes only from the qualification namespace.
4. Use the same restricted fixture namespaces as the HTTP pilot. Render the
   fixture with
   `python3 -B scripts/checks/render-gateway-https.py '<private-zone>'` from
   `services/kubernetes`. Dry-run it against the API before applying. Both
   routes use the test hostname; the one from the denied namespace must report
   `NotAllowedByListeners`. Verify the backend policy denies direct access and
   the Envoy Service still has only the reserved IP, Cilium L2 and no NodePorts.
5. From the LAN, test HTTPS with the test hostname and reserved IP using
   `curl --resolve`. Do not bypass TLS verification. Once this succeeds, set
   `gateway_qualification_dns` in the Kubernetes infrastructure inputs to the
   same private zone and reserved address. Review a saved plan that creates
   only one Technitium A record. Immediately before apply, check the
   authoritative private resolver for conflicting A, AAAA or CNAME records
   again. Do not create any public address record.
6. From the LAN and an independent tailnet client using the approved subnet
   route, resolve the test hostname through normal DNS and request it without
   a DNS override or TLS exception. Expect the reserved private IP and
   `gateway-qualification`. An on-link test or a request from the subnet router
   itself does not qualify the tailnet client path.

If the test must be withdrawn, first remove its private record and fixtures.
If n8n uses the Gateway, disable only `private_gateway.https_qualification`.
Otherwise, set `private_gateway = null`. Withdraw the test Certificate with
`gateway_https_qualification.request_certificate = false`. Keep the Issuer,
controller and credential available until the Challenge and TXT value are
gone. Then remove the test solver name and generated TLS Secret. Remove the
shared Issuer and account Secret only if no other certificate uses them.

Application roots own their routes, backend Services and access policies.
Do not attach [n8n][n8n] during qualification.

### Enable the n8n listener

1. Finish LAN and tailnet qualification first. Approve public Certificate
   Transparency disclosure for the exact application hostname. Before apply,
   confirm the shared production Issuer is Ready and owned by the runtime.
   Check for both the `n8n-production` Certificate and the
   `n8n-production-tls` Secret in `envoy-gateway-system`. Check Secret names
   only. Stop if either already exists without ownership.
2. Set `gateway_n8n_https.zone` to the approved private zone. Apply a saved
   plan that adds the exact `n8n` hostname to the existing production
   Issuer's solver and creates one separate Certificate. Preserve the
   qualification hostname and account key. Verify the Certificate is Ready,
   contains only the approved n8n name, chains to public trust, and leaves no
   challenge TXT behind.
3. Enable `private_gateway.n8n_https` in a second saved plan. It changes
   only the existing Gateway. The new listener shares port 443 and the
   reserved IP but uses its own hostname, TLS Secret and n8n-only namespace
   selector. Preserve the existing qualification listener if it is still in use.
4. Follow the [n8n attachment and DNS procedure][n8n-attach]. Do not publish
   a public A, AAAA or CNAME record.

To withdraw the application certificate, remove its DNS record and route
first. If the qualification listener remains in use, disable only
`private_gateway.n8n_https`. If n8n is the last listener, set
`private_gateway = null` instead. Reject a rollback plan that brings back
the HTTP pilot. Then set
`gateway_n8n_https.request_certificate = false` while keeping the same zone.
Wait for the Challenge and its TXT to disappear before removing the n8n
solver name or generated TLS Secret. Keep the shared Issuer, its account
Secret and credential while another certificate uses them.

## Upgrade and removal

Check both chart pins and the Gateway API compatibility before upgrading.
Review Envoy CRD schema changes separately; do not enable CRD management in
the controller chart. Internal certificates generated by the controller chart
are not the client HTTPS certificate.

Remove application routes and shared Gateway instances before the controller.
Retain the Envoy CRDs until all of their consumers are gone. Reconcile through
the owning runtime state and RKE2 Helm controller, not a second Helm release.

[exposure]: SERVICE-EXPOSURE.md
[certificates]: CERTIFICATES.md
[staging]: CERTIFICATES.md#qualify-staging-issuance
[fixture-namespaces]: examples/gateway-qualification-namespaces.yaml
[fixture]: examples/gateway-qualification.yaml
[n8n]: ../n8n/README.md
[n8n-attach]: ../n8n/README.md#attach-private-https
