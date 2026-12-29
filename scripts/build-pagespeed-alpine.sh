#!/usr/bin/env bash
# Experimental native Alpine/musl PageSpeed port, not a production package.
set -euo pipefail
out="$(realpath "${1:?output directory}")"
mkdir -p "$out"
ver=2.8.1
ngx=1.30.9
apk add --no-cache nginx="$ngx-r0" nginx-mod-dev="$ngx-r0" build-base \
  clang lld llvm linux-headers zlib-dev pcre2-dev openssl-dev curl-dev \
  brotli-dev zstd-dev libidn2-dev nghttp2-dev binutils \
  python3 perl git curl wget ca-certificates unzip zip gperf bison flex nasm \
  cmake ninja m4 patch pkgconf coreutils findutils file openjdk21-jdk
export JAVA_HOME=/usr/lib/jvm/java-21-openjdk
case "$(uname -m)" in
  x86_64) arch=amd64; suffix=""; sha=5a408715e932c0250d28bd84555f12edbf70117de42f9181691c736eacc4a992 ;;
  aarch64) arch=arm64; suffix=-arm64; sha=e20e8b0f4f240091b7a55bf17b9398bd4f40ee70ae0208dff95dd4c445fb4010 ;;
  *) exit 2 ;;
esac
# Bazelisk on AMD64 and rules_foreign_cc's downloaded CMake on ARM64
# require a glibc-compatible loader. Keep gcompat for build tools only;
# remove it after the static archive and include harvest on ARM64, before
# the final native nginx module link and strict ELF gate.
apk add --no-cache gcompat
if [ "$arch" = amd64 ]; then
  curl -fsSL -o /usr/local/bin/bazelisk "https://github.com/bazelbuild/bazelisk/releases/download/v1.29.0/bazelisk-linux-$arch"
  echo "$sha  /usr/local/bin/bazelisk" | sha256sum -c -
  chmod +x /usr/local/bin/bazelisk
fi
work="$(mktemp -d)"
cd "$work"
base="https://github.com/We-Amp/mod_pagespeed/releases/download/module-v$ver"
curl -fsSL -o SHA256SUMS "$base/SHA256SUMS"
curl -fsSL -o "mod_pagespeed-$ver.tar.gz" "$base/mod_pagespeed-$ver.tar.gz"
awk -v f="mod_pagespeed-$ver.tar.gz" '$2==f{print}' SHA256SUMS > source.sha256
test -s source.sha256
sha256sum -c source.sha256
mkdir src
tar xzf "mod_pagespeed-$ver.tar.gz" -C src --strip-components=1
rm "mod_pagespeed-$ver.tar.gz"
cd src
# Fail if the pinned upstream script changes, rather than silently using a different ABI.
python3 - <<'PY'
from pathlib import Path
p=Path("install/nginx/build_module_in_container.sh")
s=p.read_text()
def replace(a,b):
    global s
    assert s.count(a)==1, f"unexpected upstream anchor: {a}"
    s=s.replace(a,b)
replace('  *) echo "ERROR: unknown distro', '  alpine) DEF_NGINX_VER="1.30.9"; DEF_NGINX_SHA256="" ;;\n  *) echo "ERROR: unknown distro')
replace('if [ "${NGX_SRC_MODE}" = "distro" ] && { [ "${DISTRO}" = "el9" ] || [ "${DISTRO}" = "el10" ]; }; then',
        'if [ "${DISTRO}" = "alpine" ]; then\n  cp -a "/usr/src/nginx-${NGINX_SRC_VERSION}" "${NGX_SRC}"\nelif [ "${NGX_SRC_MODE}" = "distro" ] && { [ "${DISTRO}" = "el9" ] || [ "${DISTRO}" = "el10" ]; }; then')
replace('else\n  BAZEL_FLAGS+=( "--config=clang-libstdcxx13" )\nfi',
        'elif [ "${DISTRO}" = "alpine" ]; then\n  BAZEL_FLAGS+=( "--config=clang" "--repo_env=CC=clang" "--repo_env=CXX=clang++" "--java_runtime_version=local_jdk" "--tool_java_runtime_version=local_jdk" "--spawn_strategy=local" "--features=-layering_check" "--features=-parse_headers" "--features=-use_header_modules" )\nelse\n  BAZEL_FLAGS+=( "--config=clang-libstdcxx13" )\nfi')
replace('BAZEL_STARTUP=( "--output_user_root=/tmp/bazel-out" )',
        'BAZEL_STARTUP=( "--output_user_root=/tmp/bazel-out" )\nif [ "${DISTRO}" = "alpine" ]; then BAZEL_STARTUP+=( "--server_javabase=$JAVA_HOME" ); fi')
replace('NGX_HTTP_MODULES=( --with-http_ssl_module --with-http_v2_module )',
        '''NGX_HTTP_MODULES=( --with-http_ssl_module --with-http_v2_module )
if [ "${DISTRO}" = "alpine" ]; then
  mapfile -t NGX_HTTP_MODULES < <(nginx -V 2>&1 | python3 -c 'import sys, shlex
line=next(x for x in sys.stdin if x.startswith("configure arguments: "))
for a in shlex.split(line.split(": ",1)[1]):
    if a.startswith("--with-") and not a.startswith(("--with-cc-opt=", "--with-ld-opt=", "--with-perl_modules_path=", "--with-mail", "--with-stream")) and not a.endswith("=dynamic") and a not in ("--with-threads","--with-compat"):
        print(a)
')
fi''')
# Alpine's NASM has the same help-text incompatibility as the upstream
# resolute leg. Keep its actual assembly probe; do not skip it.
replace('if [ "${DISTRO}" = "resolute" ] && [ "$(uname -m)" = "x86_64" ] && [ -f vendor/aom/build/cmake/aom_optimization.cmake ]; then',
        'if { [ "${DISTRO}" = "resolute" ] || [ "${DISTRO}" = "alpine" ]; } && [ "$(uname -m)" = "x86_64" ] && [ -f vendor/aom/build/cmake/aom_optimization.cmake ]; then')
# PSOL's harvested include directories can contain a different TLS
# implementation (e.g. vendored BoringSSL). Nginx must compile against
# the same system OpenSSL as the installed nginx package, including QUIC.
replace('  [ -d "${abs}" ] && CC_OPT="${CC_OPT} -I${abs}"',
        '''  if [ "${DISTRO}" = "alpine" ] && [ -f "${abs}/openssl/ssl.h" ]; then
    echo "Alpine: not shadowing system OpenSSL with ${abs}" >&2
    continue
  fi
  [ -d "${abs}" ] && CC_OPT="${CC_OPT} -I${abs}"''')
replace('  ./configure "${CONFIGURE_ARGS[@]}"',
        '  ./configure "${CONFIGURE_ARGS[@]}" || { tail -n 150 objs/autoconf.err >&2; exit 1; }')
replace('"${SCRIPTDIR}/assert_symbol_hygiene.sh" "${OUT_SO}"',
        'if [ "${DISTRO}" = "alpine" ]; then\n  python3 /src/scripts/check-pagespeed-musl-symbols.py "${OUT_SO}"\nelse\n  "${SCRIPTDIR}/assert_symbol_hygiene.sh" "${OUT_SO}"\nfi')
# All Bazel build/aquery steps have finished before the upstream nginx link.
# Keep the ELF gate: only verified native ARM64 libgcc weak frame references may pass.
replace('echo "==> configure nginx --add-dynamic-module + make modules"',
        '''if [ "${DISTRO}" = "alpine" ] && [ "$(uname -m)" = "aarch64" ]; then
  echo "==> Remove build-tool gcompat before musl module link"
  apk del gcompat
  if apk info -e gcompat; then echo "gcompat still installed"; exit 1; fi
fi
echo "==> configure nginx --add-dynamic-module + make modules"''')
p.write_text(s)
# Static curl in the PSOL archive references these native Alpine libraries.
# Keep the private crypto archive; do not add system libssl/libcrypto.
p=Path("pagespeed/nginx/config")
s=p.read_text()
anchor="    -lstdc++\n"
assert s.count(anchor)==1
import platform
libs = "    -lbrotlidec -lzstd -lidn2 -lnghttp2"
if platform.machine() == "aarch64":
    # Record the provider of any frame-registration references. The strict
    # ELF gate verifies the exact weak references and their native libgcc provider.
    libs += " -Wl,--trace-symbol=__register_frame_info -Wl,--trace-symbol=__deregister_frame_info"
p.write_text(s.replace(anchor, anchor+libs+"\n"))
# Stock Alpine Nginx enables HTTP/3. Its configured headers require QUIC and
# HTTP/3 include paths; keep the runtime ABI instead of disabling HTTP/3.
b=Path("bazel/nginx.BUILD")
v=b.read_text()
assert v.count('        "src/event/*.h",') == 2
assert v.count('        "src/event",') == 2
v=v.replace('        "src/event/*.h",','        "src/event/*.h",\n        "src/event/quic/*.h",')
v=v.replace('        "src/event",','        "src/event",\n        "src/event/quic",\n        "src/http/v3",')
anchor='    name = "nginx_core_headers",\n    hdrs = glob([\n        "src/core/*.h",\n        "src/http/*.h",'
assert v.count(anchor) == 1
v=v.replace(anchor,anchor+'\n        "src/http/v2/*.h",\n        "src/http/v3/*.h",')
b.write_text(v)
PY
bash -n install/nginx/build_module_in_container.sh
# ARM64's official glibc launcher segfaulted in the previous experiment.
# Bootstrap the pinned Bazel source distribution using the native JDK and GCC.
bazel_cmd=bazelisk
if [ "$arch" = arm64 ]; then
  bzver="$(tr -d '\r\n' < .bazelversion)"
  test "$bzver" = 8.8.1
  mkdir "$work/bazel-bootstrap"
  (
    cd "$work/bazel-bootstrap"
    dist="bazel-$bzver-dist.zip"
    base="https://releases.bazel.build/$bzver/release"
    curl -fsSL --retry 3 -o "$dist" "$base/$dist"
    curl -fsSL --retry 3 -o "$dist.sha256" "$base/$dist.sha256"
    want="$(awk 'NR==1{print $1}' "$dist.sha256")"
    [[ "$want" =~ ^[0-9a-f]{64}$ ]]
    echo "$want  $dist" | sha256sum -c -
    mkdir source
    unzip -q "$dist" -d source
    cd source
    # On 64-bit musl off_t is already 64 bits. The glibc-only off64_t
    # name is unavailable; use the same alias Bazel uses for macOS.
    python3 - <<'BOOTSTRAP_PATCH'
from pathlib import Path
p=Path("src/tools/singlejar/port.h")
s=p.read_text()
anchor="#if defined(__APPLE__)\ntypedef off_t off64_t;"
assert s.count(anchor)==1, "Bazel singlejar portability anchor changed"
p.write_text(s.replace(anchor,"#if defined(__APPLE__) || (defined(__linux__) && !defined(__GLIBC__))\ntypedef off_t off64_t;"))
# musl uses the native 64-bit stat/fstatat interfaces, not glibc's
# legacy stat64 aliases. Keep the glibc branch unchanged.
p=Path("src/main/native/unix_jni.h")
s=p.read_text()
anchor="#if defined(__APPLE__) || defined(__FreeBSD__) || defined(__OpenBSD__)\n// stat64"
assert s.count(anchor)==1, "Bazel stat portability anchor changed"
p.write_text(s.replace(anchor, "#if defined(__APPLE__) || defined(__FreeBSD__) || defined(__OpenBSD__) || (defined(__linux__) && !defined(__GLIBC__))\n// stat64"))
p=Path("src/main/native/unix_jni_linux.cc")
s=p.read_text()
anchor="  return fstatat64(dirfd, name, statbuf, flags);"
assert s.count(anchor)==1, "Bazel fstatat portability anchor changed"
p.write_text(s.replace(anchor, "#if defined(__GLIBC__)\n"+anchor+"\n#else\n  return fstatat(dirfd, name, statbuf, flags);\n#endif"))
BOOTSTRAP_PATCH
    env EXTRA_BAZEL_ARGS="--tool_java_runtime_version=local_jdk --jobs=2" bash ./compile.sh
    install -m 755 output/bazel /usr/local/bin/bazel-native
    readelf -d /usr/local/bin/bazel-native
    if readelf -d /usr/local/bin/bazel-native | grep -E 'libc\.so\.6|ld-linux'; then exit 1; fi
  )
  bazel_cmd=/usr/local/bin/bazel-native
fi
"$bazel_cmd" --server_javabase="$JAVA_HOME" version
export SKIP_DEPS=1 BAZEL="$bazel_cmd" BAZEL_CPUS=2 MAKE_JOBS=2
so="$out/ngx_pagespeed_module-alpine3.25-nginx$ngx$suffix.so"
if ! bash install/nginx/build_module_in_container.sh alpine -o "$so"; then
  if [ -f "$so" ]; then
    readelf -Wd "$so"
    readelf -W --version-info "$so"
    readelf -W --dyn-syms "$so" | grep -E 'GLIBC_|(de)?register_frame_info' || true
  fi
  exit 1
fi
readelf -d "$so"
readelf --version-info "$so" > "$out/pagespeed-symbol-versions.txt"
if readelf -d "$so" | grep -E 'libc\.so\.6|ld-linux'; then exit 1; fi
python3 /src/scripts/check-pagespeed-musl-symbols.py "$so"
file "$so"
