#!/bin/sh
# Builds a self-contained, statically linked iperf3 (arm64, no OpenSSL) for embedding
# into Netfang.app. iperf3 is BSD-3-Clause licensed (https://github.com/esnet/iperf).
#
# Usage: Scripts/build-iperf3.sh [version]
# Result: Vendor/iperf3/bin/iperf3 and Vendor/iperf3/LICENSE
set -eu

VERSION="${1:-3.21}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/Vendor/iperf3"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

TARBALL="iperf-${VERSION}.tar.gz"
URL="https://downloads.es.net/pub/iperf/${TARBALL}"

echo "Downloading $URL"
curl -fL --proto '=https' -o "$WORK/$TARBALL" "$URL"
curl -fL --proto '=https' -o "$WORK/$TARBALL.sha256" "$URL.sha256" || true
if [ -s "$WORK/$TARBALL.sha256" ]; then
  EXPECTED="$(awk '{print $1}' "$WORK/$TARBALL.sha256")"
  ACTUAL="$(shasum -a 256 "$WORK/$TARBALL" | awk '{print $1}')"
  if [ "$EXPECTED" != "$ACTUAL" ]; then
    echo "error: SHA-256 mismatch ($ACTUAL != $EXPECTED)" >&2
    exit 1
  fi
  echo "SHA-256 verified: $ACTUAL"
else
  echo "warning: no published checksum found – verify the tarball manually." >&2
fi

tar -xzf "$WORK/$TARBALL" -C "$WORK"
cd "$WORK/iperf-${VERSION}"
export CFLAGS="-arch arm64 -O2 -mmacosx-version-min=27.0"
export LDFLAGS="-arch arm64 -mmacosx-version-min=27.0"
./configure --disable-shared --enable-static --without-openssl --disable-profiling >/dev/null
make -j"$(sysctl -n hw.ncpu)" >/dev/null

mkdir -p "$OUT/bin"
cp src/iperf3 "$OUT/bin/iperf3"
strip -x "$OUT/bin/iperf3" || true
cp LICENSE "$OUT/LICENSE"
echo "$VERSION" > "$OUT/VERSION"

echo "Linked libraries:"
otool -L "$OUT/bin/iperf3"
"$OUT/bin/iperf3" --version
echo "Done: $OUT/bin/iperf3"
