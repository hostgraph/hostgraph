# Package files from a kept .deb (D24, test/e2e/cases/pkg-member.sh),
# when the material is wrong: cannot be done, reported (exit 4), the
# path left as the session left it, the rest of the rollback done:
#   damaged   the kept .deb's sha256 differs from the record: "the kept
#             .deb is damaged" (our own read, before dpkg-deb)
#   dpkg-deb  dpkg-deb fails (a stand-in bound over it in a private
#             mount namespace): its stderr in the report
# Binary and rollback.sh; then the late part at boot (recover --late,
# the early part's marks moved to an earlier boot): exit 4, no reboot
# wanted (it changed nothing), no person needed, the marker gone.
source "$E2E/lib.sh"
setup rb-pkg-damaged
pkg_setup
source "$E2E/cases/pkg-member.sh"
member_build damaged
cat > "$S/dpkg-deb" <<'SH'
#!/bin/sh
echo "dpkg-deb: error: test stand-in fails" >&2
exit 2
SH
chmod 755 "$S/dpkg-deb"
# run_with WHAT CMD...: CMD with the material broken as WHAT says.
run_with() {
    local what=$1
    shift
    if [ "$what" = dpkg-deb ]; then
        unshare -m sh -c 'mount --bind "$1" /usr/bin/dpkg-deb && shift && exec "$@"' sh "$S/dpkg-deb" "$@"
    else
        "$@"
    fi
}
damage() {
    [ "$1" = damaged ] || return 0
    local deb
    deb=$(ls "$STATE/tx/$TX"/debs/hostgraph-testpkg_1.0_all.deb)
    printf 'X' | dd of="$deb" bs=1 seek=4000 conv=notrunc status=none
}
why() {
    case $1 in
    damaged) echo "the kept .deb is damaged" ;;
    dpkg-deb) echo "test stand-in fails" ;;
    esac
}
for what in damaged dpkg-deb; do
    for how in binary sh; do
        member_install
        member_session
        after=$(sha "$D/a.bin")
        damage $what
        rc=0
        if [ $how = binary ]; then
            run_with $what "$HG_BIN" rollback --state-dir "$STATE" "$TX" > "$S/rb.out" 2>&1 || rc=$?
        else
            run_with $what sh "$STATE/tx/$TX/rollback.sh" > "$S/rb.out" 2>&1 || rc=$?
        fi
        [ $rc = 4 ] || { cat "$S/rb.out"; die "$what $how: rollback exit $rc, want 4"; }
        grep "$D/a.bin" "$S/rb.out" | grep -q "$(why $what)" || { cat "$S/rb.out"; die "$what $how: a.bin's reason is not given"; }
        [ "$(sha "$D/a.bin")" = "$after" ] || die "$what $how: a.bin changed"
        [ "$(dpkg-query -W -f '${Version}' hostgraph-testpkg)" = 1.0 ] || die "$what $how: not back at 1.0"
        grep -qx 'setting = 1' /etc/hostgraph-testpkg/testpkg.conf || die "$what $how: conffile not back"
        dpkg --purge hostgraph-testpkg > /dev/null
    done
done

# The late part at boot.
fakeboot() {
python3 - "$STATE/tx/$1/meta.json" <<'PY'
import json, sys
p = sys.argv[1]; m = json.load(open(p))
m['host']['boot_id'] = '00000000-0000-0000-0000-0000000000aa'
json.dump(m, open(p, 'w'))
PY
}
for what in damaged dpkg-deb; do
    member_install
    member_session
    after=$(sha "$D/a.bin")
    damage $what
    fakeboot "$TX"
    rc=0
    rb "$TX" --test-crash-at before-units > "$S/rb.out" 2>&1 || rc=$?
    [ $rc = 137 ] || { cat "$S/rb.out"; die "$what boot: rollback exit $rc, want the kill (137)"; }
    RID=$(basename "$(grep -lx "rolls_back=$TX" /var/lib/hostgraph/pending/* | head -n 1)")
    "$HG_BIN" recover --boot --test-crash-at no-reboot > "$S/recover.out" 2>&1 || true
    B=$(cat /proc/sys/kernel/random/boot_id)
    for f in early files_done stepped rebooted; do
        [ -f "$STATE/tx/$RID/$f" ] && sed -i "s/$B/00000000-0000-4000-8000-0000000000bb/g" "$STATE/tx/$RID/$f"
    done
    rc=0
    run_with $what "$HG_BIN" recover --late --test-crash-at no-reboot > "$S/late.out" 2>&1 || rc=$?
    [ $rc = 4 ] || { cat "$S/recover.out" "$S/late.out"; die "$what late: exit $rc, want 4"; }
    grep "$D/a.bin" "$S/late.out" | grep -q "$(why $what)" || { cat "$S/late.out"; die "$what late: a.bin's reason is not given"; }
    ! grep -q "test: the reboot is not requested" "$S/late.out" || { cat "$S/late.out"; die "$what late: a reboot wanted for a step that changed nothing"; }
    [ ! -e "/var/lib/hostgraph/pending/$RID" ] || { cat "$S/late.out"; die "$what late: the marker is left"; }
    [ ! -e "$STATE/tx/$RID/needs_person" ] || { cat "$S/late.out" "$STATE/tx/$RID/needs_person"; die "$what late: a person needed"; }
    ! grep -q "$B" "$STATE/tx/$RID/stepped" 2>/dev/null || die "$what late: the late part's boot is marked as one that changed something"
    [ "$(sha "$D/a.bin")" = "$after" ] || die "$what late: a.bin changed"
    dpkg --purge hostgraph-testpkg > /dev/null
done
echo "rb-pkg-damaged ok"
