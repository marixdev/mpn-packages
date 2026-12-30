#!/usr/bin/env bash
# Package the native runtimes from Docker Official Images, not glibc binaries.
set -euo pipefail
major="${1:?major}"
arch="${2:?architecture}"
out="${3:?output directory}"
case "$major" in 18|20|22|24|26) ;; *) exit 2;; esac
case "$arch:$(uname -m)" in amd64:x86_64|arm64:aarch64) ;; *) exit 2;; esac
mkdir -p "$out"
out="$(realpath "$out")"
image="docker.io/library/node:$major-alpine"
docker pull --platform "linux/$arch" "$image"
test "$(docker image inspect --format '{{.Architecture}}' "$image")" = "$arch"
digest="$(docker image inspect --format '{{index .RepoDigests 0}}' "$image")"
case "$digest" in node@sha256:*|docker.io/library/node@sha256:*) ;; *) echo "Unexpected source digest: $digest" >&2; exit 1;; esac
version="$(docker run --rm --platform "linux/$arch" --entrypoint node "$digest" --version)"
[[ "$version" =~ ^v${major}\.[0-9]+\.[0-9]+$ ]]
name="node-$major-alpine3.25-$arch"
# Source digest and version are immutable provenance for the packaged bytes.
printf 'source=%s\nversion=%s\narchitecture=%s\n' "$digest" "$version" "$arch" > "$out/$name-provenance.txt"
docker run --rm --platform "linux/$arch" --entrypoint sh -v "$out:/out" -e NAME="$name" "$digest" -ec '
    cd /usr/local
    test -x bin/node
    test -L bin/npm
    test -L bin/npx
    test -d include/node
    set -- bin/node bin/npm bin/npx lib/node_modules/npm include/node
    if [ -L bin/corepack ] && [ -d lib/node_modules/corepack ]; then
        set -- "$@" bin/corepack lib/node_modules/corepack
    fi
    if [ -f LICENSE ]; then set -- "$@" LICENSE; fi
    tar -czf "/out/$NAME.tar.gz" "$@"
'
# Preserve Node's license also for image variants built from source that do not
# install LICENSE under /usr/local. The executable archive is independently hashed.
curl --proto '=https' --proto-redir '=https' -fLSs --retry 3 "https://raw.githubusercontent.com/nodejs/node/$version/LICENSE" -o "$out/$name-LICENSE.txt"
test -s "$out/$name-LICENSE.txt"
# Test only the extracted archive, in the same Alpine version as Mini Panel.
docker run --rm --platform "linux/$arch" --memory=512m --memory-swap=512m --cpus=1 \
  -e MAJOR="$major" -e EXPECTED="$version" -e ARCH="$arch" -e NAME="$name" \
  -v "$out:/out:ro" alpine:3.25 sh -ec '
    apk add --no-cache libstdc++ libgcc libatomic ca-certificates curl
    mkdir -p "/opt/node/$MAJOR"
    tar -xzf "/out/$NAME.tar.gz" -C "/opt/node/$MAJOR"
    export PATH="/opt/node/$MAJOR/bin:$PATH"
    test "$(node --version)" = "$EXPECTED"
    case "$ARCH:$(node -p process.arch)" in amd64:x64|arm64:arm64) ;; *) exit 1;; esac
    npm --version
    npx --version
    test -f "/opt/node/$MAJOR/include/node/node.h"
    mkdir -p /tmp/node-fixture && cd /tmp/node-fixture
    printf "%s\n" "{\"name\":\"fixture\",\"version\":\"1.0.0\"}" > package.json
    npm --offline --no-audit --no-fund install --ignore-scripts
    node --max-old-space-size=64 -e "require(\"http\").createServer((q,r)=>r.end(process.version)).listen(\"/tmp/node.sock\")" &
    pid=$!
    trap "kill $pid 2>/dev/null || true" EXIT
    for i in $(seq 1 20); do [ -S /tmp/node.sock ] && break; sleep 1; done
    test "$(curl -fsS --unix-socket /tmp/node.sock http://localhost/)" = "$EXPECTED"
'
(cd "$out" && sha256sum "$name.tar.gz" "$name-LICENSE.txt" "$name-provenance.txt" > SHA256SUMS && cat SHA256SUMS)
