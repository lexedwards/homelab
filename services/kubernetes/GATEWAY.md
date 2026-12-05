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

The Kubernetes runtime owns the shared `GatewayClass`, `Gateway`, and
listeners. Application roots own their routes, backend Services, and access
policies. The shared listener explicitly allows the application namespaces
that may attach routes. For [n8n][n8n], use the existing `private_gateway`
input; do not install the shared controller in its root.

Qualify an owned test route before attaching an application. Check address
allocation and advertisement, allowed and denied routes, backend policy,
trusted HTTPS, and LAN and tailnet reachability. Controller readiness alone
does not establish any of those behaviours. No public forwarding is part of
this path.

## Upgrade and removal

Check both chart pins and the Gateway API compatibility before upgrading.
Review Envoy CRD schema changes separately; do not enable CRD management in
the controller chart. Internal certificates generated by the controller chart
are not the client HTTPS certificate.

Remove application routes and shared Gateway instances before the controller.
Retain the Envoy CRDs until all of their consumers are gone. Reconcile through
the owning runtime state and RKE2 Helm controller, not a second Helm release.

[exposure]: SERVICE-EXPOSURE.md
[n8n]: ../n8n/README.md
