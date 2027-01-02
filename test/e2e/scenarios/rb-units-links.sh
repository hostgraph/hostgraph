# Enablement is compared, not believed: a unit whose links are not those its
# [Install] names (docs/rollback.md -> Units). `systemctl enable` makes only
# the latter and exits 0. By the binary and by rollback.sh:
#   bare     no [Install], one link by add-wants; the session disables it
#   extra    [Install] and another link by add-wants; the session disables it
#   edited   enabled, then its [Install] edited, before the session: the
#            rollback's enable makes a link that was not there
#   kept     a link by add-wants; the session enables it: the rollback's
#            disable takes both away
# timeout: 120
source "$E2E/lib.sh"
setup rb-units-links
[ -d /run/systemd/system ] || skip "PID 1 is not systemd"
D=/etc/systemd/system
U=hgt-rbul.service
gone() {
    rm -f "$D"/hgt-rbul-*.target.wants/$U "$D/$U" "$D"/hgt-rbul-?.target
    rmdir "$D"/hgt-rbul-?.target.wants 2> /dev/null || true
    systemctl daemon-reload || true
}
CLEANUP_HOOK=gone
links() { find "$D" -lname "*$U" -printf '%p %l\n' | sort; }
unit() { # [WANTEDBY]
    { printf '[Service]\nType=oneshot\nRemainAfterExit=yes\nExecStart=/bin/true\n'; [ -z "${1-}" ] || printf '[Install]\nWantedBy=hgt-rbul-%s.target\n' "$1"; } > "$D/$U"
    systemctl daemon-reload
}
for how in bin sh; do
    for c in bare extra edited kept; do
        gone
        for t in a b c; do echo '[Unit]' > "$D/hgt-rbul-$t.target"; done
        do=disable
        case $c in
        bare) unit ;;
        extra) unit a ;;
        edited) unit c; systemctl enable $U 2> /dev/null; unit a ;;
        kept) unit a; do=enable ;;
        esac
        [ $c != extra ] || systemctl enable $U 2> /dev/null
        [ $c = edited ] || systemctl add-wants hgt-rbul-b.target $U 2> /dev/null
        links > "$S/before"
        hg --risk-zone none -- systemctl $do $U > "$S/session.out" 2>&1 || die "$c: $(cat "$S/session.out")"
        ! links | cmp -s "$S/before" - || die "$c: the session changed no link"
        t=$(hg_newtx)
        rc=0
        if [ $how = bin ]; then rb "$t" > "$S/rb.out" 2>&1 || rc=$?; else sh "$STATE/tx/$t/rollback.sh" > "$S/rb.out" 2>&1 || rc=$?; fi
        links | diff "$S/before" - > "$S/diff" && [ $rc = 0 ] || { bad "$how $c: exit $rc, links:"; cat "$S/diff" "$S/rb.out"; }
        [ "$(systemctl show --value -p NeedDaemonReload $U)" = no ] || bad "$how $c: a daemon-reload is missing"
    done
done
no_bad
