# The reinstall must not overwrite a restored original (phase 3 step 5,
# item 2 of the boot split's review). A package file that is not a
# conffile (one.txt) was edited by the admin before the session; the
# package has a file over --max-copy-size (big.bin), so its .deb is kept
# and the rollback reinstalls it after the files; the session upgrades
# the package. The reinstall writes the package's one.txt over the
# admin's version the file pass put back: right after the reinstall, in
# the same run, the original goes back again (a state equal to the
# reinstall's record is known, not finished). Wanted end state: the
# admin's one.txt, the package at 1.0, big.bin the 1.0 one. two.txt
# (removed by the upgrade, recreated by the reinstall) differs only in
# its mode: 0600, set by the admin; also put back.
# Binary and rollback.sh; then at boot (the late part reinstalls, puts
# the original back, wants the reboot; the boot after it is clean).
source "$E2E/lib.sh"
setup rb-pkg-admin
pkg_setup
PD=/var/lib/hostgraph/pending
admin_cleanup() {
    pkg_cleanup
    local f
    for f in $PD/* $PD-parts/*; do grep -qx "state_dir=$(realpath "$STATE")" "$f" 2>/dev/null && rm -f "$f"; done
    return 0
}
CLEANUP_HOOK=admin_cleanup
marker_of() { grep -lx "rolls_back=$1" $PD/* 2>/dev/null | head -n 1; }
# The session ran in another boot.
fake_boot() {
    python3 -c 'import json, sys
p = sys.argv[1]; m = json.load(open(p)); m["host"]["boot_id"] = "00000000-0000-4000-8000-0000000000aa"
open(p, "w").write(json.dumps(m))' "$STATE/tx/$1/meta.json"
}
ONE=/usr/share/hostgraph-testpkg/one.txt
BIG=/usr/share/hostgraph-testpkg/big.bin
TWO=/usr/share/hostgraph-testpkg/two.txt

# prepare: 1.0 installed, one.txt edited by the admin; the session
# upgrades to 2.0. Sets TX.
prepare() {
    dpkg -i "$PKGS/hostgraph-testpkg_1.0_all.deb" > /dev/null
    systemctl stop hostgraph-testpkg.service
    systemctl reset-failed hostgraph-testpkg.service > /dev/null 2>&1 || true
    printf 'data file one, edited by the admin\n' > "$ONE"
    ADMIN=$(sha "$ONE")
    chmod 0600 "$TWO"
    BIG1=$(sha "$BIG")
    cp "$PKGS/hostgraph-testpkg_1.0_all.deb" /var/cache/apt/archives/
    hg --max-copy-size 1048576 -- bash -c "dpkg -i --force-confold $PKGS/hostgraph-testpkg_2.0_all.deb && systemctl stop hostgraph-testpkg.service" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "upgrade failed"; }
    rm -f /var/cache/apt/archives/hostgraph-testpkg_1.0_all.deb
    TX=$(basename "$(txdir)")
    [ "$(dpkg-query -W -f '${Version}' hostgraph-testpkg)" = 2.0 ] || die "not upgraded"
    [ "$(sha "$ONE")" != "$ADMIN" ] || die "the upgrade did not replace one.txt"
    S1=$(sha "$ONE")
}
# after WHO: the end state.
after() {
    [ "$(dpkg-query -W -f '${Version}' hostgraph-testpkg)" = 1.0 ] || die "$1: not back at 1.0"
    [ "$(sha "$BIG")" = "$BIG1" ] || die "$1: big.bin is not the 1.0 one"
    [ "$(sha "$ONE")" = "$ADMIN" ] || { cat "$ONE"; die "$1: one.txt is not the admin's version (the reinstall overwrote it)"; }
    [ "$(stat -c %a "$TWO")" = 600 ] || die "$1: two.txt's mode is not the admin's (0600): $(stat -c %a "$TWO")"
    ! systemctl is-active --quiet hostgraph-testpkg.service || systemctl stop hostgraph-testpkg.service
}

for how in binary sh; do
    prepare
    rc=0
    if [ $how = binary ]; then
        rb "$TX" > "$S/rb.out" 2>&1 || rc=$?
    else
        sh "$(txdir)/rollback.sh" > "$S/rb.out" 2>&1 || rc=$?
    fi
    cat "$S/rb.out"
    grep -q '^packages: hostgraph-testpkg 1.0 reinstalled from ' "$S/rb.out" || die "$how: no reinstall"
    after $how
    grep -q "$ONE.*the reinstall put the package's version over the original" "$S/rb.out" || die "$how: one.txt is not put back after the reinstall"
    [ $rc = 0 ] || die "$how: rollback exit $rc"
    grep -q '^verify:' "$S/rb.out" && die "$how: a verify line"
    echo "$how: the admin's one.txt back after the reinstall"
    if [ $how = binary ]; then
        # A rollback of that rollback: its part first, then its own
        # steps (the put-back after the part included): the session's end.
        RID=$(sed -n 's/^rollback transaction \([^ ]*\) .*/\1/p' "$S/rb.out")
        [ -n "$RID" ] || die "binary: no rollback transaction in the report"
        rc=0; rb "$RID" > "$S/rbr.out" 2>&1 || rc=$?
        cat "$S/rbr.out"
        [ $rc = 0 ] || die "binary: rollback of the rollback exit $rc"
        [ "$(dpkg-query -W -f '${Version}' hostgraph-testpkg)" = 2.0 ] || die "binary: the rollback of the rollback did not bring 2.0 back"
        [ "$(sha "$ONE")" = "$S1" ] || die "binary: one.txt is not the session's after the rollback of the rollback"
        echo "binary: the rollback of the rollback brought the session's end back"
        systemctl stop hostgraph-testpkg.service > /dev/null 2>&1 || true
    fi
    dpkg --purge hostgraph-testpkg > /dev/null
done

# At boot (another boot, faked): crashed after its file steps; the early
# part leaves the reinstall to the late part, which reinstalls, puts
# one.txt and two.txt back again in the same run and wants the reboot;
# after it (the marks moved to an earlier boot) the late part finds a
# clean boot: exit 0, no second reboot.
prepare
fake_boot "$TX"
rc=0; rb "$TX" --test-crash-at after-end-times > "$S/rbk.out" 2>&1 || rc=$?
[ $rc = 137 ] || { cat "$S/rbk.out"; die "boot: not killed at after-end-times (exit $rc)"; }
M=$(marker_of "$TX"); RID=$(basename "$M")
"$HG_BIN" recover --boot --test-crash-at no-reboot > "$S/rec1.out" 2>&1 || true
grep -q "early part done: .*packages are reinstalled in the late part" "$S/rec1.out" || { cat "$S/rec1.out"; die "boot: the early part did not leave the reinstall to the late part"; }
rc=0; "$HG_BIN" recover --late --test-crash-at no-reboot > "$S/rec2.out" 2>&1 || rc=$?
cat "$S/rec1.out" "$S/rec2.out"
[ $rc = 0 ] || die "boot: recover --late exit $rc"
grep -q "$ONE.*the reinstall put the package's version over the original" "$S/rec2.out" || die "boot: one.txt is not put back after the reinstall"
grep -q "test: the reboot is not requested" "$S/rec2.out" || die "boot: no reboot wanted after the reinstall"
[ "$(sha "$ONE")" = "$ADMIN" ] || die "boot: one.txt is not the admin's version before the reboot"
B=$(cat /proc/sys/kernel/random/boot_id)
for f in early files_done stepped rebooted reinstalled; do
    [ -f "$STATE/tx/$RID/$f" ] && sed -i "s/$B/00000000-0000-4000-8000-0000000000bb/g" "$STATE/tx/$RID/$f"
done
systemctl stop hostgraph-testpkg.service
rc=0; "$HG_BIN" recover --late --test-crash-at no-reboot > "$S/rec3.out" 2>&1 || rc=$?
cat "$S/rec3.out"
[ $rc = 0 ] && [ ! -e "$M" ] || die "boot: after the reboot (exit $rc)"
grep -q "test: the reboot is not requested" "$S/rec3.out" && die "boot: a second reboot (the boot after the reinstall is not clean)"
grep -q 'CONFLICT\|SKIPPED\|forced\|^verify:' "$S/rec3.out" && die "boot: the boot after the reboot changed or reported something"
after boot
echo "boot: the late part put the admin's one.txt back after the reinstall; the boot after its reboot is clean"
dpkg --purge hostgraph-testpkg > /dev/null
pkg_cleanup
