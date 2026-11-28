#!/usr/bin/env bash
set -euo pipefail

[[ "$(dpkg --print-architecture)" == amd64 ]]
version=1.8.2
release="crowdsec-v$version"
sha256sum --check <<'EOF'
6e0b2add0ff3231dca3db7146834d7fea028215b915e2da39ebe30fc9f11436f  crowdsec-release.tgz
198fa694dee3f87684bd26b9ae5227e07f016cc7a3ac187d0036afaf8d08d2da  LICENSE
EOF
tar -xf crowdsec-release.tgz -- "$release/cmd/crowdsec/crowdsec" "$release/cmd/crowdsec-cli/cscli" \
  "$release/config/patterns" "$release/config/profiles.yaml" "$release/config/simulation.yaml"

install -d package/{DEBIAN,etc/crowdsec,usr/bin,usr/share/crowdsec,usr/share/doc/homelab-crowdsec} /dist
install -m 0755 "$release/cmd/crowdsec/crowdsec" "$release/cmd/crowdsec-cli/cscli" package/usr/bin/
cp -a "$release/config/patterns" package/etc/crowdsec/
install -m 0644 "$release/config/"{profiles,simulation}.yaml package/usr/share/crowdsec/
install -m 0644 LICENSE package/usr/share/doc/homelab-crowdsec/copyright

cat >package/DEBIAN/control <<EOF
Package: homelab-crowdsec
Version: $version-1
Architecture: amd64
Maintainer: Homelab operator
Depends: ca-certificates
Conflicts: crowdsec
Description: Pinned CrowdSec engine and CLI for the homelab reverse proxy
 Installs upstream binaries, patterns, and policy defaults without registering
 an account, detecting local services, updating the Hub, or starting daemons.
EOF
artifact="homelab-crowdsec_${version}-1_amd64.deb"
dpkg-deb --build --root-owner-group package "/dist/$artifact"
(cd /dist && sha256sum "$artifact" >SHA256SUMS)
