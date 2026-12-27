#!/usr/bin/env bash
# Package the successfully smoke-tested module; use throwaway CI signing keys only.
set -euo pipefail
out="${1:?output directory}"
apk add --no-cache alpine-sdk nginx=1.30.9-r0 libstdc++ libxml2 pcre2 libcurl
apk update
export PACKAGER="Mini Panel experimental CI <ci@example.invalid>"
export REPODEST=/tmp/mpn-apk-repo
mkdir -p "$REPODEST" /tmp/mpn-aports/testing/mpn-nginx-mod-modsecurity "$out/apk"
# Root in a disposable container needs no doas/sudo. Alpine 3.25 uses XDG.
abuild-keygen -a -n
key="$(find "${XDG_CONFIG_HOME:-$HOME/.config}/abuild" -maxdepth 1 -name '*.rsa.pub' -print -quit 2>/dev/null || true)"
if [ -z "$key" ] && [ -d "$HOME/.abuild" ]; then
    key="$(find "$HOME/.abuild" -maxdepth 1 -name '*.rsa.pub' -print -quit)"
fi
test -f "$key"
export PACKAGER_PRIVKEY="${key%.pub}"
test -f "$PACKAGER_PRIVKEY"
install -m 644 "$key" /etc/apk/keys/
cp "$key" "$out/apk/"
export MPN_BUILD_OUTPUT="$out"
cd /tmp/mpn-aports/testing/mpn-nginx-mod-modsecurity
cat > APKBUILD <<'EOF'
pkgname=mpn-nginx-mod-modsecurity
pkgver=3.0.17
pkgrel=0
pkgdesc="Experimental ModSecurity module for Alpine nginx 1.30.9-r0"
url="https://github.com/marixdev/mpn-packages"
arch="x86_64 aarch64"
license="Apache-2.0 AND ISC"
depends="nginx=1.30.9-r0 libstdc++ libxml2 pcre2 libcurl"
options="!check !strip"
builddir="$srcdir"
package() {
    install -D -m 755 "$MPN_BUILD_OUTPUT"/ngx_http_modsecurity_module-*.so "$pkgdir/usr/lib/nginx/modules/ngx_http_modsecurity_module.so"
    mkdir -p "$pkgdir/etc/nginx/modules" "$pkgdir/usr/share/mpn/modsecurity" "$pkgdir/usr/share/licenses/$pkgname"
    printf '%s\n' 'load_module /usr/lib/nginx/modules/ngx_http_modsecurity_module.so;' > "$pkgdir/etc/nginx/modules/60_modsecurity.conf"
    cp -a "$MPN_BUILD_OUTPUT/package-data/config/." "$pkgdir/usr/share/mpn/modsecurity/"
    cp "$MPN_BUILD_OUTPUT"/coreruleset-*.tar.gz "$pkgdir/usr/share/mpn/modsecurity/"
    cp -a "$MPN_BUILD_OUTPUT/package-data/licenses/." "$pkgdir/usr/share/licenses/$pkgname/"
}
EOF
# r1 exists only to exercise the APK upgrade path with the same verified module.
for rel in 0 1; do
    sed -i "s/^pkgrel=.*/pkgrel=$rel/" APKBUILD
    abuild -F
    built="$(find "$REPODEST" -name "mpn-nginx-mod-modsecurity-3.0.17-r$rel.apk" -print -quit)"
    test -f "$built"
    cp "$built" "$out/apk/"
done
echo "Experimental CI keys only; do not trust these packages for production."
