---
name: Separate reverse proxy route publication from activation
status: accepted
---

# Separate Reverse Proxy Route Publication From Activation

## Context

Adding a route must not replace or reprovision the shared proxy. Service
definitions already own their DNS records and service-scoped OpenBao access.
A proxy route needs the same ownership boundary without giving its publisher
control over shared security policy or live traffic.

## Decision

Each service publishes its own structured, secret-free route declaration to an
assigned key in private, versioned RustFS storage. A publisher can update only
its own key. To withdraw a route, publish a withdrawal as a new version instead
of deleting the object. The AWS provider's destroy path can remove older versions
as well as the current object, so publishers cannot create delete markers or
purge versions.

The proxy consumes an operator-approved set of exact object versions. It owns
configuration rendering, TLS, CrowdSec, telemetry, and explicit activation with
a graceful reload. A publisher cannot submit raw Nginx directives, change shared
policy, or activate a route. Save the approved version set outside the proxy VM.

## Consequences

- Publishing has no live effect. Fetch or validation failure leaves the active
  configuration alone. Failed post-reload checks restore the previous release.
- The VM can continue serving its local configuration when RustFS is unavailable.
  Recovering a lost VM requires access to retained approved versions and the
  independent OpenBao credentials; it does not use the most recent uploads.
- An operator must coordinate activation and service-owned DNS changes. Test a
  new route before publishing its DNS alias where needed.
- Route declarations and release approval use published interfaces, not another
  service's state. OpenBao still owns shared secrets infrastructure, Technitium
  still owns zones, and the proxy still owns its VM and reload lifecycle.
