# Nginx Lua Module Package

Build the Lua and NDK modules for the proxy's pinned upstream Nginx package
on Debian 13 amd64. Debian's prebuilt dynamic modules depend on the
distribution Nginx ABI, not the upstream build. This package compiles the
modules against the exact upstream source version and does not rebuild Nginx.
It also installs the pinned CrowdSec Lua bouncer and its HTTP client under
`/usr/share/reverse-proxy/lua`.

`appsec-decision.patch` keeps the proxy's response policy separate from the
upstream bouncer's fallback ban. An explicit allow passes inspection, a
verified AppSec ban returns `403`, and missing or invalid decisions return
`503`. The patch also reads HTTP/2 request bodies without `Content-Length`
with the pinned Nginx/Lua pair. Recheck these behaviors before dropping or
updating the patch. `lapi-decision.patch` returns a decision error rather
than treating an invalid IP or range value as a successful lookup. The
package alone does not enable policy on any route.

Use local rootless Podman on amd64. Choose a new empty output directory
outside the repository, then run these commands from this directory:

```bash
podman --remote=false build --output "type=local,dest=<output-directory>" .
```

The build downloads checksum-verified upstream source archives and uses
signed Debian packages for build dependencies and `lua-resty-core`. It
produces one `.deb` and `SHA256SUMS`. Keep both in protected operator
artifact storage; do not publish the package from the live proxy.

Verify `SHA256SUMS` and the package's dependency before publishing it to the
approved [runtime APT repository]. Cloud-init installs it with the matching
Nginx package. It has no maintainer scripts and does not
enable the modules, start Nginx, or enroll CrowdSec. The proxy owns module
activation and validates the full managed configuration before reloading.

When changing the Nginx pin, rebuild the module package and verify the new
pair with `nginx -t` and an actual Lua request before rollout. Keep the
previous compatible packages for rollback.

[runtime APT repository]: ../README.md
