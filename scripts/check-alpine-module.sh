#!/usr/bin/env bash
# Smoke-test the module in a fresh Alpine container, without gcompat or compiler.
set -euo pipefail
module="${1:?modsecurity or pagespeed}"
apk add --no-cache nginx=1.30.9-r0 curl libstdc++ libxml2 pcre2
if [ "$module" = pagespeed ]; then
  apk add --no-cache libgcc brotli-libs zstd-libs libidn2 nghttp2-libs binutils python3
fi
if apk info -e gcompat; then echo "unexpected gcompat runtime"; exit 1; fi
case "$module" in
  modsecurity) pattern='ngx_http_modsecurity_module-*.so' ;;
  pagespeed) pattern='ngx_pagespeed_module-*.so' ;;
  *) exit 2 ;;
esac
so="$(find /out -name "$pattern")"
test -f "$so"
if [ "$module" = pagespeed ]; then
  python3 /src/scripts/check-pagespeed-musl-symbols.py "$so"
fi
mkdir -p /w/www /w/cache /w/tmp /w/logs
chmod 755 /w /w/www
chmod 777 /w/cache /w/tmp
printf '<html><head></head><body>\n  <p>hello</p>\n<!-- a comment -->\n</body></html>\n' > /w/www/index.html
case "$module" in
  modsecurity)
    cat > /w/module.conf <<'EOF'
modsecurity on;
modsecurity_rules '
  SecRuleEngine On
  SecRule ARGS "@contains attack" "id:1001,phase:2,deny,status:403"
';
EOF
    ;;
  pagespeed)
    cat > /w/module.conf <<'EOF'
pagespeed on;
pagespeed FileCachePath /w/cache;
pagespeed RewriteLevel CoreFilters;
pagespeed EnableFilters remove_comments,collapse_whitespace;
EOF
    ;;
esac
cat > /w/nginx.conf <<EOF
load_module $so;
pid /w/nginx.pid;
error_log /w/error.log info;
events { worker_connections 64; }
http {
  access_log off;
  client_body_temp_path /w/tmp;
  server {
    listen 127.0.0.1:18082;
    include /w/module.conf;
    root /w/www;
  }
}
EOF
nginx -t -c /w/nginx.conf -p /w/
nginx -c /w/nginx.conf -p /w/
trap 'nginx -s stop -c /w/nginx.conf -p /w/ || true; cat /w/error.log' EXIT
sleep 2
url=http://127.0.0.1:18082/index.html
curl --fail --max-time 15 -sS -D /w/headers -o /w/body "$url"
case "$module" in
  modsecurity)
    test "$(curl --max-time 15 -sS -o /dev/null -w '%{http_code}' "$url?x=attack")" = 403
    ;;
  pagespeed)
    curl --fail --max-time 15 -sS -D /w/headers -o /w/body "$url"
    grep -qi '^x-page-speed:' /w/headers
    grep -q 'hello' /w/body
    if grep -q 'a comment' /w/body; then echo "PageSpeed did not rewrite HTML"; exit 1; fi
    ;;
esac
echo "PASS: $module functional smoke on stock Alpine $(uname -m)"
