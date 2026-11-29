# Reverse Proxy Packages

Set `package_repository` to the approved HTTPS APT repository for the
proxy runtime. Use its armored public signing key. It must publish signed
`trixie/main` metadata for amd64 and serve these reviewed packages:

- `homelab-crowdsec` from the [CrowdSec build].
- `homelab-nginx-lua` from the [Nginx Lua build].
- `otelcol-contrib` from the [Collector Contrib release]. Verify the Debian
  package against the release's matching SHA-256 file before publishing it.

Use the exact versions pinned in [`cloud-init.tf`]. Keep versions used by
approved builds and rollback available. Do not build, sign, or publish
packages from the live proxy. Cloud-init never receives a repository signing
key's private half or a package download credential.
The suite selects Debian 13; package pins select the runtime versions. No
approved shared repository URL is defined in Git yet.

[CrowdSec build]: crowdsec/README.md
[Nginx Lua build]: nginx-lua/README.md
[Collector Contrib release]: https://github.com/open-telemetry/opentelemetry-collector-releases/releases/tag/v0.166.0
[`cloud-init.tf`]: ../infrastructure/cloud-init.tf
