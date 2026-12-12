#!/usr/bin/env bash
# Build hostgraph-testpkg 1.0 and 2.0 from the sources next to this script.
#   build.sh OUTDIR  ->  OUTDIR/hostgraph-testpkg_{1.0,2.0}_all.deb, and
#                        OUTDIR/hostgraph-testpkg.deb (a copy of 1.0)
# 2.0 changes the conffile, one.txt and big.bin (2 MiB, over a lowered
# --max-copy-size: the .deb path of a package rollback), and renames
# two.txt to three.txt.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
out=${1:?usage: build.sh OUTDIR}
rm -rf "$out"
mkdir -p "$out"
for v in 1.0 2.0; do
    src=$out/src-$v
    cp -a "$here/hostgraph-testpkg" "$src"
    sed "s/@VERSION@/$v/" "$src/DEBIAN/control.in" > "$src/DEBIAN/control"
    rm "$src/DEBIAN/control.in"
    head -c 2097152 < <(yes "hostgraph-testpkg $v big file") > "$src/usr/share/hostgraph-testpkg/big.bin"
    if [ $v = 2.0 ]; then
        sed -i 's/^setting = 1$/setting = 2/' "$src/etc/hostgraph-testpkg/testpkg.conf"
        printf 'data file one, 2.0\n' > "$src/usr/share/hostgraph-testpkg/one.txt"
        mv "$src/usr/share/hostgraph-testpkg/two.txt" "$src/usr/share/hostgraph-testpkg/three.txt"
    fi
    find "$src" -path "$src/DEBIAN" -prune -o -type d -exec chmod 0755 {} + -o -type f -exec chmod 0644 {} +
    chmod 0755 "$src/DEBIAN" "$src/DEBIAN/postinst" "$src/DEBIAN/prerm" "$src/DEBIAN/postrm"
    chmod 0644 "$src/DEBIAN/control" "$src/DEBIAN/conffiles"
    dpkg-deb --root-owner-group --build "$src" "$out/hostgraph-testpkg_${v}_all.deb"
done
cp "$out/hostgraph-testpkg_1.0_all.deb" "$out/hostgraph-testpkg.deb"
