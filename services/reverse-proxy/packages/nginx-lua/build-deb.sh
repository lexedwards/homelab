#!/usr/bin/env bash
set -euo pipefail

[[ "$(dpkg --print-architecture)" == amd64 ]]
nginx=1.30.8
ndk=0.3.4
lua=0.10.28
resty_core=0.1.31-1

get() {
  local output=$1 digest=$2 url=$3
  curl -q --fail --silent --show-error --location --max-time 60 --output "$output" "$url"
  printf '%s  %s\n' "$digest" "$output" | sha256sum --check -
}

get nginx.tar.gz f867314ada32e717b949930859656c48a72dc6657aec598db58af2f98a40e1c1 \
  "https://nginx.org/download/nginx-$nginx.tar.gz"
get ndk.tar.gz 14a28063294f645d457b1eb10e3c23bbba44398f1c5f021421b58b6f8ab31662 \
  "https://codeload.github.com/vision5/ngx_devel_kit/tar.gz/refs/tags/v$ndk"
get lua.tar.gz 634827d54de6216cb0502d14f76610788b3a3e33160e91d5578d6db0d9a34a20 \
  "https://codeload.github.com/openresty/lua-nginx-module/tar.gz/refs/tags/v$lua"

for archive in nginx.tar.gz ndk.tar.gz lua.tar.gz; do tar -xf "$archive"; done
export LUAJIT_INC=/usr/include/luajit-2.1 LUAJIT_LIB=/usr/lib/x86_64-linux-gnu
export DEB_BUILD_MAINT_OPTIONS=hardening=+all
(
  cd "nginx-$nginx"
  ./configure --with-compat --with-http_ssl_module --with-http_v2_module \
    --with-cc-opt="$(dpkg-buildflags --get CPPFLAGS) $(dpkg-buildflags --get CFLAGS)" \
    --with-ld-opt="$(dpkg-buildflags --get LDFLAGS)" \
    --add-dynamic-module="../ngx_devel_kit-$ndk" --add-dynamic-module="../lua-nginx-module-$lua"
  make -j4 modules
)

apt-get download "lua-resty-core=$resty_core"
dpkg-deb -x "lua-resty-core_${resty_core}_all.deb" resty
package="$PWD/package"
modules="$package/usr/lib/nginx/modules"
docs="$package/usr/share/doc/homelab-nginx-lua"
install -d "$package/DEBIAN" "$modules" "$docs" "$package/usr/share/lua/5.1" /dist
install -m 0644 "nginx-$nginx/objs/"{ndk_http_module,ngx_http_lua_module}.so "$modules/"
install -m 0644 "ngx_devel_kit-$ndk/LICENSE" "$docs/copyright-ndk"
install -m 0644 "lua-nginx-module-$lua/README.markdown" "$docs/README-lua.markdown"
install -m 0644 "resty/usr/share/doc/lua-resty-core/copyright" "$docs/copyright-resty-core"
cp -a resty/usr/share/lua/5.1/resty "$package/usr/share/lua/5.1/"

version="$nginx-1"
cat >"$package/DEBIAN/control" <<EOF
Package: homelab-nginx-lua
Version: $version
Architecture: amd64
Maintainer: Homelab operator
Depends: nginx (= $nginx-1~trixie), libc6, libluajit-5.1-2, lua-resty-lrucache
Conflicts: libnginx-mod-http-lua, libnginx-mod-http-ndk, lua-resty-core
Description: Version-matched Lua and NDK modules for the homelab Nginx proxy
 Installs dynamic modules and the matching Lua resty core files without
 changing the proxy configuration or starting services.
EOF
artifact="homelab-nginx-lua_${version}_amd64.deb"
dpkg-deb --build --root-owner-group "$package" "/dist/$artifact"
(cd /dist && sha256sum "$artifact" >SHA256SUMS)
