#!/bin/sh
# Experimental musl PHP 8.2 build on Alpine 3.25. No release publication.
set -eu
version="${1:?PHP version}"
sha="${2:?SHA256}"
out="${3:?output directory}"
case "$version" in 8.2.[0-9]*) ;; *) echo "only 8.2 is currently ported" >&2; exit 2;; esac
echo "$version" | grep -Eq '^8\.2\.[0-9]+$'
echo "$sha" | grep -Eq '^[0-9a-f]{64}$'
case "$(uname -m)" in x86_64) arch=amd64;; aarch64) arch=arm64;; *) exit 2;; esac
grep -Eq '^VERSION_ID="?3\.25(\.[0-9]+)?"?$' /etc/os-release
prefix=/opt/mpn/php/8.2
test ! -e "$prefix"
apk add --no-cache build-base linux-headers autoconf bison re2c pkgconf xz tar curl ca-certificates \
  libxml2-dev curl-dev sqlite-dev oniguruma-dev openssl-dev libzip-dev zlib-dev \
  libpng-dev libjpeg-turbo-dev libwebp-dev freetype-dev pax-utils fcgi
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cd "$work"
curl -fLSs --retry 2 --proto '=https' --proto-redir '=https' "https://www.php.net/distributions/php-$version.tar.xz" -o php.tar.xz
printf '%s  php.tar.xz\n' "$sha" | sha256sum -c -
mkdir src
tar -xJf php.tar.xz -C src --strip-components=1
cd src
./configure --prefix="$prefix" --with-config-file-path="$prefix/etc" --with-config-file-scan-dir="$prefix/etc/conf.d" \
  --enable-fpm --disable-cgi --enable-opcache --enable-mbstring --enable-mysqlnd --with-mysqli=mysqlnd --with-pdo-mysql=mysqlnd \
  --with-sqlite3 --with-pdo-sqlite --with-curl --with-openssl --with-zlib --with-zip --enable-gd --with-jpeg --with-freetype --with-webp \
  > "$work/configure.log" 2>&1 || { tail -100 "$work/configure.log"; exit 1; }
make -j"$(nproc)" > "$work/build.log" 2>&1 || { tail -100 "$work/build.log"; exit 1; }
make install > "$work/install.log" 2>&1 || { tail -100 "$work/install.log"; exit 1; }
install -d "$prefix/etc/conf.d" "$prefix/etc/php-fpm.d"
install -m 0644 php.ini-production "$prefix/etc/php.ini"
ext="$("$prefix/bin/php-config" --extension-dir)"
test -s "$ext/opcache.so"
printf 'zend_extension=%s/opcache.so\nopcache.memory_consumption=32\n' "$ext" > "$prefix/etc/conf.d/10-opcache.ini"
"$prefix/bin/php" -v
"$prefix/bin/php" -r 'foreach (["mysqli","pdo_mysql","pdo_sqlite","sqlite3","curl","openssl","zip","mbstring","gd","xml","Zend OPcache"] as $m) { if (!extension_loaded($m)) {fwrite(STDERR, "missing $m\n"); exit(1);} } if ((new SQLite3(":memory:"))->querySingle("SELECT 42") != 42) exit(1);'
cat > "$prefix/etc/php-fpm.conf" <<EOF
[global]
pid = /run/mpn-php82-fpm.pid
error_log = /dev/stderr
include = $prefix/etc/php-fpm.d/*.conf
EOF
mkdir -p /srv/php-test
printf '%s\n' '<?php echo "PHP_FPM_OK ".PHP_VERSION." ".(new SQLite3(":memory:"))->querySingle("SELECT 42");' >/srv/php-test/index.php
cat > "$prefix/etc/php-fpm.d/test.conf" <<'EOF'
[test]
user = nobody
group = nobody
listen = /run/mpn-php82-test.sock
listen.mode = 0600
pm = ondemand
pm.max_children = 1
EOF
"$prefix/sbin/php-fpm" -t
"$prefix/sbin/php-fpm"
for i in $(seq 1 10); do test -S /run/mpn-php82-test.sock && break; sleep 1; done
SCRIPT_FILENAME=/srv/php-test/index.php REQUEST_METHOD=GET cgi-fcgi -bind -connect /run/mpn-php82-test.sock | grep -F "PHP_FPM_OK $version 42"
kill "$(cat /run/mpn-php82-fpm.pid)"
rm -f "$prefix/etc/php-fpm.d/test.conf"
mkdir -p "$out"
scanelf -nR "$prefix" > "$out/php-$version-alpine3.25-$arch-dependencies.txt"
tar -C / -cJf "$out/php-$version-alpine3.25-$arch.tar.xz" "opt/mpn/php/8.2"
(cd "$out"; sha256sum "php-$version-alpine3.25-$arch.tar.xz")
