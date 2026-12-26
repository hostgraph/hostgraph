# `systemctl enable U` where the directory of its target's links does not
# exist yet: PID 1 makes the directory and the link (docs/rollback.md ->
# Units, item 2). The rollback disables U before the file steps, so that
# link does not keep the directory: no conflict, by the binary (b) and by
# rollback.sh (s), the dry run included.
# With --no-units nothing takes the link away: a conflict (exit 3). A link
# somebody else made in the directory stays one too, and nothing changes.
source "$E2E/lib.sh"
setup rb-units-wants
[ -d /run/systemd/system ] || skip "PID 1 is not systemd"
U=hgt-rbw
UD=/usr/local/lib/systemd/system
W=/etc/systemd/system/$U.target.wants
made_ud= made_parent=
[ -d $UD ] || made_ud=1
[ -d ${UD%/*} ] || made_parent=1
w_gone() {
    systemctl disable --now $U-a.service $U-b.service > /dev/null 2>&1 || true
    rm -rf "${W:?}" "${E:?}"
    rm -f "${UD:?}/$U-a.service" "${UD:?}/$U-b.service" "${UD:?}/$U.target"
    systemctl daemon-reload || true
}
w_cleanup() {
    w_gone
    [ -z "$made_ud" ] || rmdir $UD 2> /dev/null || true
    [ -z "$made_parent" ] || rmdir ${UD%/*} 2> /dev/null || true
    return 0
}
CLEANUP_HOOK=w_cleanup
prepare() {
    w_gone
    mkdir -p $UD "$E"
    echo before > "$E/f"
    printf '[Unit]\nDescription=Hostgraph e2e target\n' > $UD/$U.target
    for x in a b; do
        printf '[Unit]\nDescription=Hostgraph e2e %s\n[Service]\nExecStart=/bin/sleep infinity\n[Install]\nWantedBy=%s.target\n' $x $U > $UD/$U-$x.service
    done
    systemctl daemon-reload
    [ ! -e $W ] || die "$W exists"
    hg -- bash -c "echo changed > $E/f; systemctl enable --now $U-a.service" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "session failed"; }
    [ -L $W/$U-a.service ] || die "no link in $W"
    T=$(txdir)
}
roll() { # HOW ARGS...
    local how=$1
    shift
    RC=0
    if [ $how = b ]; then rb "$(basename "$T")" "$@" > "$S/rb.out" 2>&1 || RC=$?
    else sh "$T/rollback.sh" "$@" > "$S/rb.out" 2>&1 || RC=$?; fi
}
conflict() { # CASE NAME: exit 3 for NAME's link, nothing changed
    [ $RC = 3 ] || { cat "$S/rb.out"; bad "$1: exit $RC, want 3"; return; }
    grep -q "directory holds $2, " "$S/rb.out" || { cat "$S/rb.out"; bad "$1: the conflict does not name $2"; }
    grep -qx changed "$E/f" || bad "$1: the file went back"
    [ -L $W/$U-a.service ] && systemctl is-active --quiet $U-a.service || bad "$1: a was disabled or stopped"
}
for how in b s; do
    prepare
    roll $how --no-units
    conflict "$how --no-units" $U-a.service
    roll $how --dry-run
    [ $RC = 0 ] || { cat "$S/rb.out"; bad "$how: dry run: exit $RC"; }
    [ -L $W/$U-a.service ] || die "$how: the dry run took the link away"
    ln -s $UD/$U-b.service $W/$U-b.service
    roll $how
    conflict "$how, somebody else's link" $U-b.service
    rm -f "${W:?}/${U:?}-b.service"
    roll $how
    [ $RC = 0 ] || { cat "$S/rb.out"; bad "$how: exit $RC"; }
    [ ! -e $W ] || bad "$how: $W is still there"
    grep -qx before "$E/f" || bad "$how: the file is not back"
    [ "$(systemctl is-enabled $U-a.service 2>&1)" = disabled ] || bad "$how: a is $(systemctl is-enabled $U-a.service 2>&1)"
    ! systemctl is-active --quiet $U-a.service || bad "$how: a runs"
    echo "$how: done"
done
no_bad
