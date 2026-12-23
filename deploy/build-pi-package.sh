#!/usr/bin/env bash
# Run from a checkout alongside dewalt-sound and dewalt-sound-kit. Requires Docker.
set -euo pipefail

server=$(cd "$(dirname "$0")/.." && pwd)
kit="$server/../dewalt-sound-kit"
payload="$server/../dewalt-sound/PiInstaller/Sources/PiInstaller/ServerPayload"
test -f "$kit/Package.swift"
if [[ -n "${PI_OUTPUT_DIR:-}" ]]; then
    payload=$PI_OUTPUT_DIR
    mkdir -p "$payload"
else
    test -f "$payload/install.py"
fi
tmp=$(mktemp -d)
trap 'rm -f "$tmp/server-arm64.gz" "$tmp/server.sha256"; rmdir "$tmp"' EXIT

# Keep compiled Linux code separate from macOS SwiftPM caches. Only the gzip data goes to stdout.
docker run --rm --platform linux/arm64 \
    -v "$server:/source/server:ro" -v "$kit:/source/kit:ro" \
    swift:6.4.1-bookworm bash -euc '
    mkdir -p /build
    cd /build
    for target in kit server; do
        mkdir "dewalt-sound-$target"
        cp -R /source/$target/{Sources,Tests,Package.swift} "dewalt-sound-$target/"
    done
    cp /source/server/Package.resolved dewalt-sound-server/
    cd dewalt-sound-server
    swift build --force-resolved-versions --product dewalt-sound-server -c release -j 4 --static-swift-stdlib >&2
    binary=.build/release/dewalt-sound-server
    strip "$binary"
    readelf -h "$binary" | grep -q AArch64
    deps=$(ldd "$binary")
    if grep -Eq "not found|libswift|libFoundation" <<<"$deps"; then
        printf "%s\n" "$deps" >&2
        exit 1
    fi
    gzip -n -9 -c "$binary"
' > "$tmp/server-arm64.gz"

gzip -t "$tmp/server-arm64.gz"
shasum -a 256 "$tmp/server-arm64.gz" | cut -d' ' -f1 > "$tmp/server.sha256"
cp "$server"/deploy/*.service "$payload/"
cp "$tmp"/server* "$payload/"
echo "Updated $payload"
