#!/usr/bin/env bash
# Build hostgraph-testpkg.deb from the sources next to this script.
#   build.sh OUTDIR  ->  OUTDIR/hostgraph-testpkg.deb
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
out=${1:?usage: build.sh OUTDIR}
rm -rf "$out"
mkdir -p "$out"
cp -a "$here/hostgraph-testpkg" "$out/src"
chmod 0755 "$out/src/DEBIAN" "$out/src/DEBIAN/postinst" "$out/src/DEBIAN/postrm"
chmod 0644 "$out/src/DEBIAN/control" "$out/src/DEBIAN/conffiles"
find "$out/src" -path "$out/src/DEBIAN" -prune -o -type d -exec chmod 0755 {} + -o -type f -exec chmod 0644 {} +
dpkg-deb --root-owner-group --build "$out/src" "$out/hostgraph-testpkg.deb"
