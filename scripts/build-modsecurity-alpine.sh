#!/usr/bin/env bash
# Experimental Alpine-native ModSecurity module; source matched to signed nginx-mod-dev APK.
set -euo pipefail
el=alpine3.25
out="${1:?output directory}"
NGINX_VERSION=1.30.9
CONNECTOR_VERSION=1.0.4
CONNECTOR_SHA256=6bdc7570911be884c1e43aaf85046137f9fde0cfa0dd4a55b853c81c45a13313
MODSEC_VERSION=3.0.17
MODSEC_SHA256=f283b33d5c21130fd3a15c84a93a1abe12bd1949edaf44288b12af571b671a50
YAJL_VERSION=2.1.0
YAJL_SHA256=3fb73364a5a30efe615046d07e6db9d09fd2b41c763c5f7d3bfb121cd5c5ac5a
CRS_VERSION=4.25.2
CRS_SHA256=a3ecf5d5b0f8001e2eaf2006448fc8e22d6b645d7fc1c71268be5b99a7395a2d
case "$(uname -m)" in
  x86_64) suffix="" ;;
  aarch64) suffix="-arm64" ;;
  *) echo "unsupported CPU $(uname -m)" >&2; exit 2 ;;
esac

apk add --no-cache nginx="${NGINX_VERSION}-r0" nginx-mod-dev="${NGINX_VERSION}-r0" \
  build-base autoconf automake libtool pkgconf cmake file curl ca-certificates \
  pcre2-dev libxml2-dev curl-dev openssl-dev zlib-dev linux-headers python3 bison flex
nginx -V

work="$(mktemp -d)"
cd "$work"
fetch() { # url sha256 file
  curl -fsSL --proto '=https' -o "$3" "$1"
  echo "$2  $3" | sha256sum -c - > /dev/null || { echo "$3 from $1 does not match its checksum" >&2; exit 1; }
}
fetch "https://github.com/owasp-modsecurity/ModSecurity-nginx/releases/download/v${CONNECTOR_VERSION}/modsecurity-nginx-v${CONNECTOR_VERSION}.tar.gz" "$CONNECTOR_SHA256" connector.tgz
fetch "https://github.com/owasp-modsecurity/ModSecurity/releases/download/v${MODSEC_VERSION}/modsecurity-v${MODSEC_VERSION}.tar.gz" "$MODSEC_SHA256" modsec.tgz
fetch "https://github.com/lloyd/yajl/archive/refs/tags/${YAJL_VERSION}.tar.gz" "$YAJL_SHA256" yajl.tgz
fetch "https://github.com/coreruleset/coreruleset/archive/refs/tags/v${CRS_VERSION}.tar.gz" "$CRS_SHA256" crs.tgz
cp -a "/usr/src/nginx-${NGINX_VERSION}" nginx
mkdir connector modsec yajl crs
for p in connector modsec yajl crs; do tar xzf "$p.tgz" -C "$p" --strip-components=1; done

# yajl: static, position-independent, so it can sit inside a shared object.
prefix="$work/prefix"
# YAJL 2.1.0 CLI targets use the removed CMake LOCATION policy. Build only the library.
sed -i '/^ADD_SUBDIRECTORY(test)/,$d' yajl/CMakeLists.txt
(cd yajl && mkdir build && cd build &&
  cmake -DCMAKE_POLICY_VERSION_MINIMUM=3.5 -DCMAKE_INSTALL_PREFIX="$prefix" -DCMAKE_POSITION_INDEPENDENT_CODE=ON -DCMAKE_BUILD_TYPE=Release .. > "$work/yajl.log" 2>&1 &&
  make -j"$(nproc)" >> "$work/yajl.log" 2>&1 && make install >> "$work/yajl.log" 2>&1) || { tail -30 "$work/yajl.log"; exit 1; }
rm -f "$prefix"/lib*/libyajl.so*
# yajl names its static library libyajl_s.a; -lyajl looks for libyajl.a.
for d in "$prefix"/lib*; do [ -f "$d/libyajl_s.a" ] && ln -sf libyajl_s.a "$d/libyajl.a"; done

# libmodsecurity: static only, with -fPIC.
(cd modsec &&
  ./configure --prefix="$prefix" --enable-static --disable-shared --with-pic --with-pcre2 --with-yajl="$prefix" \
    --without-geoip --without-maxmind --without-lua --without-ssdeep --without-lmdb --disable-doxygen-doc --disable-examples \
    > "$work/modsec-configure.log" 2>&1 || { tail -40 "$work/modsec-configure.log"; exit 1; }
  # Only the library and its headers; the command line tools are not needed.
  # The library needs the bundled code under others/ (libinjection, mbedtls), which the top Makefile builds first.
  make -C others -j"$(nproc)" > "$work/modsec-make.log" 2>&1 || { tail -40 "$work/modsec-make.log"; exit 1; }
  make -C src -j"$(nproc)" >> "$work/modsec-make.log" 2>&1 || { tail -40 "$work/modsec-make.log"; exit 1; }
  # headers/ has no Makefile of its own; src installs the library, and the headers are copied by hand.
  make -C src install > /dev/null
  mkdir -p "$prefix/include" && cp -r headers/modsecurity "$prefix/include/")
libdir="$(dirname "$(find "$prefix" -name libmodsecurity.a | head -1)")"
yajl_a="$(find "$prefix" -name 'libyajl_s.a' | head -1)"
[ -f "$libdir/libmodsecurity.a" ] && [ -f "$yajl_a" ] || { echo "the static libraries were not built" >&2; exit 1; }

# The connector links -lmodsecurity; with only the .a in that folder, the linker takes the static one. Its own dependencies are
# added after it, in the order the linker needs them.
# The connector's config only knows how to add yajl (YAJL_EXTRA); the other libraries a static libmodsecurity needs are appended
# to the same place, so they come after -lmodsecurity both in its link test and in the link of the module.
deps="$yajl_a -lpcre2-8 -lxml2 -lcurl -lstdc++ -lm"
sed -i "s|^YAJL_EXTRA=\$|YAJL_EXTRA=\"$deps\"|" "$work/connector/config"
grep -q "^YAJL_EXTRA=\"$deps\"" "$work/connector/config" || { echo "could not add the libraries to the connector's config" >&2; exit 1; }
# Compatibility flags from the actual installed nginx; omit separately built modules.
mapfile -t args < <(nginx -V 2>&1 | python3 -c 'import sys, shlex
line=next(x for x in sys.stdin if x.startswith("configure arguments: "))
for a in shlex.split(line.split(": ",1)[1]):
    if not a.startswith(("--add-", "--with-cc-opt=", "--with-ld-opt=", "--with-perl_modules_path=")) and not a.endswith("=dynamic") and not a.startswith(("--with-mail", "--with-stream")):
        print(a)
')
cd nginx
export MODSECURITY_INC="$prefix/include" MODSECURITY_LIB="$libdir" NGX_IGNORE_RPATH=YES
./configure "${args[@]}" --add-dynamic-module="$work/connector" > "$work/configure.log" 2>&1 ||
  { grep -A12 'ModSecurity library' "$work/objs/autoconf.err" 2> /dev/null | tail -20; tail -20 "$work/configure.log"; tail -30 objs/autoconf.err 2> /dev/null; exit 1; }
make -j"$(nproc)" modules > "$work/make.log" 2>&1 || { tail -40 "$work/make.log"; exit 1; }

mkdir -p "$out"
so="$out/ngx_http_modsecurity_module-${el}-nginx${NGINX_VERSION}${suffix}.so"
cp objs/ngx_http_modsecurity_module.so "$so"
strip --strip-unneeded "$so"
readelf -d "$so"
if readelf -d "$so" | grep -Eq "libc\.so\.6|ld-linux"; then echo "Unexpected glibc dependency"; exit 1; fi
if readelf -d "$so" | grep -E '\(NEEDED\).*lib(modsecurity|yajl)'; then echo "FAIL the module needs a shared libmodsecurity or libyajl" >&2; exit 1; fi
{
  echo "distro: ${el} ($(. /etc/os-release; echo "$PRETTY_NAME"))"
  echo "cpu: $(uname -m)"
  echo "nginx: ${NGINX_VERSION} (Alpine signed APK)"
  echo "connector: ${CONNECTOR_VERSION}"
  echo "libmodsecurity: ${MODSEC_VERSION} (static, inside the module)"
  echo "yajl: ${YAJL_VERSION} (static, inside the module)"
  echo "libc: musl (Alpine)"
  echo "links:"
  readelf -d "$so" | sed -n '/NEEDED/p'
} | tee "$out/info-${el}${suffix}.txt"

# The OWASP Core Rule Set is published next to the module, as the panel installs it on EL (there is no package).
crsout="$out/coreruleset-${CRS_VERSION}.tar.gz"
[ -f "$crsout" ] || cp "$work/crs.tgz" "$crsout"

# --- test: the module has to load and has to block ---------------------------------------------------------------------------
t="$(mktemp -d)"
chmod 755 "$t"
mkdir -p "$t/www" "$t/logs"
echo hello > "$t/www/index.html"
cp "$work/modsec/modsecurity.conf-recommended" "$t/modsecurity.conf"
cp "$work/modsec/unicode.mapping" "$t/unicode.mapping"
sed -i 's/^SecRuleEngine .*/SecRuleEngine On/' "$t/modsecurity.conf"
cp "$work/crs/crs-setup.conf.example" "$t/crs-setup.conf"
# Files consumed by the experimental APK packager (do not auto-enable WAF).
mkdir -p "$out/package-data/licenses" "$out/package-data/config"
cp "$work/modsec/modsecurity.conf-recommended" "$out/package-data/config/modsecurity.conf.example"
cp "$work/modsec/unicode.mapping" "$out/package-data/config/"
cp "$work/crs/crs-setup.conf.example" "$out/package-data/config/"
cp "$work/modsec/LICENSE" "$out/package-data/licenses/ModSecurity.txt"
cp "$work/connector/LICENSE" "$out/package-data/licenses/ModSecurity-nginx.txt"
cp "$work/yajl/COPYING" "$out/package-data/licenses/YAJL.txt"
cp "$work/crs/LICENSE" "$out/package-data/licenses/OWASP-CRS.txt"
cat > "$t/simple.conf" << EOF
Include $t/modsecurity.conf
SecRule ARGS "@contains attack" "id:1001,phase:2,deny,status:403,log"
EOF
cat > "$t/crs.conf" << EOF
Include $t/modsecurity.conf
Include $t/crs-setup.conf
Include $work/crs/rules/*.conf
EOF
conf() {
  cat > "$t/nginx-$2.conf" << EOF
load_module $so;
pid $t/$2.pid;
error_log $t/$2.log info;
events { worker_connections 64; }
http {
  access_log off;
  server {
    listen 127.0.0.1:18081;
    modsecurity on;
    modsecurity_rules_file $1;
    root $t/www;
    location / { try_files \$uri /index.html; }
  }
}
EOF
}
code() { curl --max-time 15 -s -o /dev/null -w '%{http_code}' "$@"; }
fail=0
expect() { if [ "$2" = "$3" ]; then echo "ok    $1 -> $3"; else echo "FAIL  $1 -> $3 (wanted $2)"; fail=1; fi; }
# The workers of the nginx.org package run as "nginx" and must read the rules.
chmod -R a+rX "$work/crs" "$t"
chmod 755 "$work"

conf "$t/simple.conf" simple
nginx -t -c "$t/nginx-simple.conf" -p "$t/"
nginx -c "$t/nginx-simple.conf" -p "$t/"
sleep 1
expect "plain rule, normal request" 200 "$(code 'http://127.0.0.1:18081/?x=hello')"
expect "plain rule, attack" 403 "$(code 'http://127.0.0.1:18081/?x=attack')"
expect "JSON body is parsed (yajl)" 403 "$(code -H 'Content-Type: application/json' --data '{"x":"attack"}' 'http://127.0.0.1:18081/')"
nginx -s stop -c "$t/nginx-simple.conf" -p "$t/"
sleep 1

conf "$t/crs.conf" crs
nginx -t -c "$t/nginx-crs.conf" -p "$t/"
nginx -c "$t/nginx-crs.conf" -p "$t/"
sleep 2
expect "OWASP CRS, normal request" 200 "$(code 'http://127.0.0.1:18081/index.html?page=2')"
expect "OWASP CRS, SQL injection" 403 "$(code "http://127.0.0.1:18081/?id=1%27%20OR%20%271%27%3D%271")"
expect "OWASP CRS, XSS" 403 "$(code 'http://127.0.0.1:18081/?q=%3Cscript%3Ealert(1)%3C/script%3E')"
expect "OWASP CRS, scanner" 403 "$(code -A 'sqlmap/1.7' 'http://127.0.0.1:18081/')"
nginx -s stop -c "$t/nginx-crs.conf" -p "$t/"
if [ "$fail" != 0 ]; then
  echo "--- nginx error logs ---"
  for f in "$t"/*.log; do echo "# $f"; tail -n 12 "$f"; done
fi
exit "$fail"
