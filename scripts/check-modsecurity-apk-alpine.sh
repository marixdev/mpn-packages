#!/usr/bin/env bash
# Run in a disposable clean Alpine container; never allow unsigned packages.
set -euo pipefail
apk add --no-cache nginx=1.30.9-r0 curl
cp /out/apk/*.rsa.pub /etc/apk/keys/
pkg=mpn-nginx-mod-modsecurity
module=/usr/lib/nginx/modules/ngx_http_modsecurity_module.so
conf=/etc/nginx/modules/60_modsecurity.conf
apk add "/out/apk/$pkg-3.0.17-r0.apk"
apk info -e "$pkg=3.0.17-r0"
test -f "$module" && test -f "$conf"
nginx -t
mkdir -p /w/www /w/logs /w/tmp
echo hello >/w/www/index.html
cat >/w/nginx.conf <<'EOF'
include /etc/nginx/modules/60_modsecurity.conf;
pid /w/nginx.pid;
error_log /w/error.log info;
events { worker_connections 64; }
http {
    access_log off;
    client_body_temp_path /w/tmp;
    server {
        listen 127.0.0.1:18084;
        modsecurity on;
        modsecurity_rules '
            SecRuleEngine On
            SecRule ARGS "@contains attack" "id:1001,phase:2,deny,status:403"
        ';
        root /w/www;
    }
}
EOF
smoke() {
    nginx -t -p /w/ -c /w/nginx.conf
    nginx -p /w/ -c /w/nginx.conf
    trap 'nginx -s stop -p /w/ -c /w/nginx.conf || true; cat /w/error.log' EXIT
    sleep 1
    curl -fsS --max-time 10 http://127.0.0.1:18084/index.html | grep -q hello
    test "$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 'http://127.0.0.1:18084/index.html?x=attack')" = 403
    nginx -s stop -p /w/ -c /w/nginx.conf
    trap - EXIT
    sleep 1
}
smoke
apk add "/out/apk/$pkg-3.0.17-r1.apk"
apk info -e "$pkg=3.0.17-r1"
if apk info -e "$pkg=3.0.17-r0"; then echo "old revision is still installed" >&2; exit 1; fi
nginx -t
smoke
apk del "$pkg"
if apk info -e "$pkg"; then echo "package still installed" >&2; exit 1; fi
test ! -e "$module" && test ! -e "$conf"
nginx -t
apk add "/out/apk/$pkg-3.0.17-r0.apk"
apk info -e "$pkg=3.0.17-r0"
smoke
echo "PASS: signed APK install, upgrade, remove, reinstall, functional nginx smoke"
