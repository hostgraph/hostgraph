# A package file that was not saved and got a second name before its first one
# went, with its version in a kept .deb (docs/rollback.md -> The plan, Package files):
# the last name is moved back, and the .deb has nothing left to do; if what is left
# was written to, the .deb's content goes there. Binary and rollback.sh.
source "$E2E/lib.sh"
setup rb-pkg-lastname
pkg_setup
source "$E2E/cases/pkg-member.sh"
member_build damaged
P=$D/a.bin
for how in binary sh; do
    for c in "" "echo x >> $D/keep.bin;"; do
        dpkg --purge hostgraph-testpkg > /dev/null 2>&1 || true
        rm -f "$D/keep.bin"
        member_install; ino=$(stat -c %i "$P")
        cp "$S/debs/hostgraph-testpkg_1.0_all.deb" /var/cache/apt/archives/
        hg --max-copy-size 1048576 -- sh -c "ln $P $D/keep.bin; rm $P; $c dpkg -i --force-confold $S/debs/hostgraph-testpkg_2.0_all.deb" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "upgrade failed"; }
        systemctl stop hostgraph-testpkg.service
        rm -f /var/cache/apt/archives/hostgraph-testpkg_1.0_all.deb
        TX=$(basename "$(txdir)")
        [ -n "$(ls "$STATE/tx/$TX/debs")" ] || die "no .deb was kept"
        member_rollback $how
        member_state > "$S/mstate.after"
        diff "$S/mstate.before" "$S/mstate.after" || { cat "$S/rb.out"; die "$how, $c: not as before"; }
        [ ! -e "$D/keep.bin" ] || die "$how, $c: keep.bin is still there"
        [ -n "$c" ] || [ "$(stat -c %i "$P")" = "$ino" ] || { cat "$S/rb.out"; die "$how: not the same file"; }
        [ "$(dpkg-query -W -f '${Version}' hostgraph-testpkg)" = 1.0 ] || die "$how, $c: not back at 1.0"
        grep "$D/a.bin\|$D/keep.bin" "$S/rb.out" | cut -c1-160 || true
        rm -f "$D/keep.bin"
    done
done
echo "rb-pkg-lastname ok"
