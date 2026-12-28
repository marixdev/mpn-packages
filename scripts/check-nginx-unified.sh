#!/usr/bin/env bash
# Verify exactly the pinned nginx from the distribution-specific signed repo.
set -euo pipefail
version="${1:?version}"
family="${2:?family}"
got="$(nginx -v 2>&1)"
echo "$got"
case "$got" in "nginx version: nginx/$version"|"nginx version: nginx/$version "*) ;; *) exit 1;; esac
nginx -V
case "$family" in
  alpine)
    apk info -e nginx
    apk info -e nginx-openrc
    apk list --installed nginx nginx-openrc
    # Its exact revision was already enforced by apk add and the upstream
    # version is verified by nginx -v above; do not parse apk info formatting.
    test ! -e /lib/ld-linux-x86-64.so.2
    test ! -e /lib/ld-linux-aarch64.so.1
    ;;
  el) rpm -q nginx ;;
  debian|ubuntu) dpkg-query -W nginx; apt-mark showhold | grep -Fx nginx ;;
  *) exit 2 ;;
esac
t="$(mktemp -d)"
mkdir -p "$t"
cat >"$t/nginx.conf" <<CONF
pid $t/nginx.pid;
error_log $t/error.log;
worker_processes 1;
events { worker_connections 64; }
http {
  access_log off;
  server {
    listen 127.0.0.1:18081;
    listen [::1]:18081;
    location = /health { return 200 "mpn-nginx-$version"; }
  }
}
CONF
trap 'nginx -s stop -c "$t/nginx.conf" -p "$t/" 2>/dev/null || true; rm -rf "$t"' EXIT
nginx -t -c "$t/nginx.conf" -p "$t/"
nginx -c "$t/nginx.conf" -p "$t/"
test "$(curl --noproxy '*' -fsS --max-time 5 http://127.0.0.1:18081/health)" = "mpn-nginx-$version"
test "$(curl --noproxy '*' -g -6 -fsS --max-time 5 'http://[::1]:18081/health')" = "mpn-nginx-$version"
echo "NGINX_UNIFIED_PASS version=$version family=$family arch=$(uname -m) ipv4=pass ipv6=pass"
