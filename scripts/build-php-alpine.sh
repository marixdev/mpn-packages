#!/bin/sh
# Experimental musl PHP builds on Alpine 3.25; no production release publication.
# Older PHP and its private OpenSSL are end-of-life. Only successful test
# artifacts are produced, and Mini Panel must not offer them until integrated.
set -eu
version="${1:?PHP version}"
sha="${2:?SHA256}"
out="${3:?output directory}"
echo "$version" | grep -Eq '^(5\.6|7\.[0-4]|8\.[0-2])\.[0-9]+$'
echo "$sha" | grep -Eq '^[0-9a-f]{64}$'
mm="${version%.*}"
slot="$(printf %s "$mm" | tr -d .)"
major="${version%%.*}"
case "$(uname -m)" in x86_64) arch=amd64;; aarch64) arch=arm64;; *) exit 2;; esac
grep -Eq '^VERSION_ID="?3\.25(\.[0-9]+)?"?$' /etc/os-release
prefix=/opt/mpn/php/$mm
test ! -e "$prefix"
apk add --no-cache build-base linux-headers autoconf bison re2c pkgconf xz tar curl ca-certificates perl \
  libxml2-dev curl-dev sqlite-dev libpq-dev oniguruma-dev openssl-dev libzip-dev zlib-dev bzip2-dev \
  libpng-dev libjpeg-turbo-dev libwebp-dev freetype-dev pax-utils fcgi python3
case "$mm" in 8.1|8.2) apk add --no-cache icu-dev; export CXXFLAGS="-O2 -std=c++17";; esac
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cd "$work"
download() {
  curl -fLSs --retry 2 --proto '=https' --proto-redir '=https' "$1" -o "$2"
}
if ! download "https://www.php.net/distributions/php-$version.tar.xz" php.tar.xz; then
  download "https://museum.php.net/php$major/php-$version.tar.xz" php.tar.xz
fi
printf '%s  php.tar.xz\n' "$sha" | sha256sum -c -
mkdir src
tar -xJf php.tar.xz -C src --strip-components=1
# Native OpenSSL 3 is used for PHP 8.1/8.2. For older PHP, reuse the
# checksummed private/static compatibility build used by the EL pipeline.
# Never replace the host's TLS library or add an obsolete APK repository.
ossl_arg=--with-openssl
case "$mm" in
  5.6|7.*|8.0)
    if [ "$mm" = 5.6 ]; then
      osslv=1.0.2u
      osslsha=ecd0c6ffb493dd06707d38b14bb4d8c2288bb7033735606569d8f90f89669d16
    else
      osslv=1.1.1w
      osslsha=cf3098950cb4d853ad95c0841f1f9c6d3dc102dccfcacd521d93925208b76ac8
    fi
    tag="OpenSSL_$(printf %s "$osslv" | tr . _)"
    download "https://github.com/openssl/openssl/releases/download/$tag/openssl-$osslv.tar.gz" openssl.tgz
    printf '%s  openssl.tgz\n' "$osslsha" | sha256sum -c -
    mkdir openssl
    tar -xzf openssl.tgz -C openssl --strip-components=1
    ossl="$work/ossl"
    (
      cd openssl
      if [ "$mm" = 5.6 ]; then
        ./config --prefix="$ossl" --openssldir=/etc/ssl --libdir=lib no-shared no-ssl2 no-ssl3 -fPIC
        make depend
        make
      else
        ./config --prefix="$ossl" --openssldir=/etc/ssl --libdir=lib no-shared no-tests -fPIC
        make -j"$(nproc)"
      fi
      make install_sw
    ) >"$work/openssl.log" 2>&1 || { tail -100 "$work/openssl.log"; exit 1; }
    export PKG_CONFIG_PATH="$ossl/lib/pkgconfig"
    # Shared libcurl can use the system OpenSSL; hide the obsolete static symbols.
    export LDFLAGS="-Wl,--exclude-libs,ALL"
    export CFLAGS="-O2 -fPIC -fcommon -std=gnu99 -Wno-error -Wno-error=incompatible-pointer-types -Wno-error=int-conversion -Wno-error=implicit-function-declaration -Wno-error=implicit-int"
    ossl_arg="--with-openssl=$ossl"
    ;;
esac

# PHP <= 7.3 uses freetype-config, removed in modern FreeType.
case "$mm" in
  5.6|7.[0-3])
    if ! command -v freetype-config >/dev/null; then
      printf '#!/bin/sh\ncase "$1" in --cflags) exec pkg-config --cflags freetype2;; --libs) exec pkg-config --libs freetype2;; --version) exec pkg-config --modversion freetype2;; esac\n' > /usr/local/bin/freetype-config
      chmod +x /usr/local/bin/freetype-config
    fi
    ;;
esac
cd src
# musl's fopencookie seek callback takes off_t *, not an integer value.
# Upstream PHP fixed the legacy fallback in 8.2; use its pointer branch
# for our musl-only builds (also preserves TSRMLS_FETCH in PHP 5.6).
python3 - <<'PY'
from pathlib import Path
import re
p = Path("main/streams/cast.c")
s = p.read_text()
if re.search(r"static int stream_cookie_seeker\(void \*cookie, off_t \*position, int whence\)", s):
    print("native musl seeker already present")
else:
    pat = r"# ifdef COOKIE_SEEKER_USES_OFF64_T\n(static int stream_cookie_seeker\(void \*cookie, (?:__)?off64_t \*position, int whence\)\n\{.*?\n\})\n# else\nstatic int stream_cookie_seeker\(void \*cookie, (?:zend_)?off_t position, int whence\)\n\{.*?\n\}\n# endif"
    def musl(m):
        return re.sub(r"(?:__)?off64_t \*position", "off_t *position", m.group(1), count=1)
    patched, count = re.subn(pat, musl, s, flags=re.S)
    if count != 1:
        raise SystemExit("unrecognized fopencookie seek callback")
    p.write_text(patched)
    print("patched native musl fopencookie seeker")
PY
set -- --prefix="$prefix" --with-config-file-path="$prefix/etc" --with-config-file-scan-dir="$prefix/etc/conf.d" \
  --enable-fpm --disable-cgi --enable-opcache --enable-mbstring --enable-mysqlnd --with-mysqli=mysqlnd --with-pdo-mysql=mysqlnd \
  --with-sqlite3 --with-pdo-sqlite --with-pgsql=/usr --with-pdo-pgsql=/usr --with-curl "$ossl_arg" --with-zlib --with-bz2 \
  --enable-bcmath=shared --enable-exif=shared --enable-ftp=shared --enable-soap=shared --enable-sockets=shared
case "$mm" in 8.1|8.2) set -- "$@" --enable-intl=shared;; esac
case "$mm" in
  5.6)
    # Same ARM64 register constraint fix as the checked EL build.
    sed -i 's/: "=X"(__tmpvar), "=X"(usedval)/: "=\&r"(__tmpvar), "=\&r"(usedval)/; s/: "X"(a), "X"(b));/: "r"(a), "r"(b));/' Zend/zend_multiply.h
    grep -q '"=&r"(__tmpvar), "=&r"(usedval)' Zend/zend_multiply.h
    export LIBS="-ldl -lpthread"
    set -- "$@" --with-mysql=mysqlnd --with-libxml-dir=/usr --enable-xml --enable-dom --enable-simplexml --enable-xmlreader --enable-xmlwriter \
      --enable-zip --with-gd --with-jpeg-dir=/usr --with-png-dir=/usr --with-freetype-dir=/usr
    ;;
  7.[0-3])
    set -- "$@" --with-libxml-dir=/usr --enable-xml --enable-dom --enable-simplexml --enable-xmlreader --enable-xmlwriter \
      --enable-zip --with-libzip --with-gd --with-jpeg-dir=/usr --with-png-dir=/usr --with-webp-dir=/usr --with-freetype-dir=/usr
    ;;
  *)
    set -- "$@" --with-zip --enable-gd --with-jpeg --with-freetype --with-webp
    ;;
esac
./configure "$@" >"$work/configure.log" 2>&1 || { tail -100 "$work/configure.log"; exit 1; }
make -j"$(nproc)" >"$work/build.log" 2>&1 || { grep -m8 -B2 -A5 'error:' "$work/build.log" || true; tail -70 "$work/build.log"; exit 1; }
make install >"$work/install.log" 2>&1 || { tail -100 "$work/install.log"; exit 1; }
install -d "$prefix/etc/conf.d" "$prefix/etc/php-fpm.d"
install -m 0644 php.ini-production "$prefix/etc/php.ini"
ext="$("$prefix/bin/php-config" --extension-dir)"
test -s "$ext/opcache.so"
# Optional modules stay shared, so per-site PHP configuration can disable them.
for module in bcmath exif ftp soap sockets; do
  test -s "$ext/$module.so"
  printf 'extension=%s/%s.so\n' "$ext" "$module" > "$prefix/etc/conf.d/20-$module.ini"
done
case "$mm" in
  8.1|8.2)
    test -s "$ext/intl.so"
    printf 'extension=%s/intl.so\n' "$ext" > "$prefix/etc/conf.d/20-intl.ini"
    "$prefix/bin/php" -r 'exit(extension_loaded("intl") && class_exists("IntlDateFormatter") ? 0 : 1);'
    mkdir -p "$out"
    cp "$ext/intl.so" "$out/php-$version-alpine3.25-$arch-intl.so"
    ;;
esac
printf 'zend_extension=%s/opcache.so\nopcache.memory_consumption=32\n' "$ext" > "$prefix/etc/conf.d/10-opcache.ini"
printf 'openssl.cafile=/etc/ssl/certs/ca-certificates.crt\ncurl.cainfo=/etc/ssl/certs/ca-certificates.crt\n' > "$prefix/etc/conf.d/00-ca.ini"
cat > "$prefix/etc/php-fpm.conf" <<EOF
[global]
pid = /run/mpn-php$slot-fpm.pid
error_log = /dev/stderr
include = $prefix/etc/php-fpm.d/*.conf
EOF
# The same smoke test runs again on the unpacked artifact in a clean image.
sh /src/test-php-alpine-runtime.sh "$version"
mkdir -p "$out"
scanelf -nR "$prefix" > "$out/php-$version-alpine3.25-$arch-dependencies.txt"
scanelf --needed --nobanner --format '%n#p' --recursive "$prefix" | tr ',' '\n' | awk 'NF {print $1}' | grep -E '^[A-Za-z0-9_.+-]+\.so(\.[A-Za-z0-9_.+-]+)?$' | sort -u > "$out/runtime-libraries.txt"
test -s "$out/runtime-libraries.txt"
# Do not package development headers or a build-only pool.
rm -rf "$prefix/include" "$prefix/php/man" "$prefix/man" "$prefix/lib/php/build" "$prefix/bin/phpize" "$prefix/bin/php-config"
tar -C / -cJf "$out/php-$version-alpine3.25-$arch.tar.xz" "opt/mpn/php/$mm"
(cd "$out"; sha256sum "php-$version-alpine3.25-$arch.tar.xz" > SHA256SUMS; cat SHA256SUMS)
