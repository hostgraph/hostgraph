# The .deb that a session keeps for files it could not save stands for their originals: it
# is on disk before it counts, also when it is a second name of the file in apt's cache.
source "$E2E/lib.sh"
setup pkg-deb-synced
command -v strace > /dev/null || skip "no strace"
[ "$(stat -c %d "$S")" = "$(stat -c %d /var/cache/apt/archives)" ] || skip "apt's cache is on another filesystem"
pkg_setup
DEB=/var/cache/apt/archives/hostgraph-testpkg_1.0_all.deb
dpkg -i "$PKGS/hostgraph-testpkg_1.0_all.deb" > /dev/null
systemctl stop hostgraph-testpkg.service
cp "$PKGS/hostgraph-testpkg_1.0_all.deb" "$DEB"
strace -f -y -o "$S/trace" -e trace=fsync,linkat,renameat,renameat2 "$HG_BIN" trace --state-dir "$STATE" --max-copy-size 1048576 -- \
    dpkg -i --force-confold "$PKGS/hostgraph-testpkg_2.0_all.deb" > "$S/o" 2>&1 || { cat "$S/o"; die "session"; }
KEPT=$STATE/tx/$(hg_newtx)/debs/hostgraph-testpkg_1.0_all.deb
[ "$(stat -c %i "$KEPT")" = "$(stat -c %i "$DEB")" ] || die "the kept .deb is not a link of apt's"
grep -n 'hostgraph-testpkg_1.0_all.deb' "$S/trace" | tee "$S/calls"
sync=$(grep -m 1 'fsync(.*= 0$' "$S/calls" | cut -d: -f1)
named=$(grep -m 1 'rename.*= 0$' "$S/calls" | cut -d: -f1)
[ -n "$sync" ] && [ -n "$named" ] && [ "$sync" -lt "$named" ] || die "the kept .deb is not synced before it has its name"
rb "$(hg_newtx)" > "$S/out" 2>&1 || { cat "$S/out"; die "rollback"; }
echo "the kept .deb is synced"
