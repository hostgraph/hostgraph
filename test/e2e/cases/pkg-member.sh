# Package files from a kept .deb (D24): the mapping between a live path
# and a member, one case per scenario (rb-pkg-alias, rb-pkg-divert,
# rb-pkg-hardlink, rb-pkg-statoverride, rb-pkg-cap), the outcome rule
# (rb-pkg-notpkg, rb-pkg-damaged, rb-pkg-failed). Sourced after lib.sh, setup and
# pkg_setup.
#
# member_build CASE: hostgraph-testpkg 1.0 and 2.0 into $S/debs, the
# test package with files over a lowered --max-copy-size (1 MiB) whose
# content differs between the versions:
#   alias        ./lib/hostgraph-testpkg/alias.bin (/lib -> usr/lib)
#   divert       ./usr/share/hostgraph-testpkg/div.bin, diverted
#                locally to div.bin.distrib before 1.0 is installed
#   hardlink     ./usr/share/hostgraph-testpkg/hl1.bin and hl2.bin, one
#                inode in the package
#   statoverride ./usr/share/hostgraph-testpkg/so.bin, 0600 by a
#                statoverride added before 1.0 is installed
#   cap          ./usr/share/hostgraph-testpkg/cap.bin, cap_net_raw+ep
#                set by the admin after 1.0 is installed
#   notpkg       a.bin and b.bin; b.bin edited by the admin before the
#                session (not the package's version)
#   damaged      a.bin
#   failed       a.bin
# MEMBER_PATHS: the live paths of the case's files.

member_build() {
    MCASE=$1
    local v src f
    D=/usr/share/hostgraph-testpkg
    case $MCASE in
    alias) MEMBER_PATHS="/usr/lib/hostgraph-testpkg/alias.bin" ;;
    divert) MEMBER_PATHS="$D/div.bin.distrib" ;;
    hardlink) MEMBER_PATHS="$D/hl1.bin $D/hl2.bin" ;;
    statoverride) MEMBER_PATHS="$D/so.bin" ;;
    cap) MEMBER_PATHS="$D/cap.bin" ;;
    notpkg) MEMBER_PATHS="$D/a.bin $D/b.bin" ;;
    damaged | failed) MEMBER_PATHS="$D/a.bin" ;;
    *) die "member_build: unknown case $MCASE" ;;
    esac
    [ $MCASE != alias ] || [ "$(readlink /lib)" = usr/lib ] || skip "/lib is not a link to usr/lib"
    if [ $MCASE = cap ]; then command -v setcap > /dev/null && command -v getcap > /dev/null || skip "setcap is not installed"; fi
    mkdir -p "$S/debs"
    for v in 1.0 2.0; do
        src=$S/debs/src-$v
        rm -rf "$src"
        cp -a "$PKGS/src-$v" "$src"
        big() { head -c 1572864 < <(yes "hostgraph-testpkg $v $1") > "$2"; }
        case $MCASE in
        alias) mkdir -p "$src/lib/hostgraph-testpkg"; big alias "$src/lib/hostgraph-testpkg/alias.bin" ;;
        divert) big div "$src$D/div.bin" ;;
        hardlink) big hl "$src$D/hl1.bin"; ln "$src$D/hl1.bin" "$src$D/hl2.bin" ;;
        statoverride) big so "$src$D/so.bin" ;;
        cap) big cap "$src$D/cap.bin" ;;
        notpkg) big a "$src$D/a.bin"; big b "$src$D/b.bin" ;;
        damaged | failed) big a "$src$D/a.bin" ;;
        esac
        find "$src" -path "$src/DEBIAN" -prune -o -type d -exec chmod 0755 {} + -o -type f -exec chmod 0644 {} +
        dpkg-deb --root-owner-group --build "$src" "$S/debs/hostgraph-testpkg_${v}_all.deb" > /dev/null
    done
    member_hooks
}

# What the admin did before 1.0 (diversion, statoverride), undone at
# the end.
member_hooks() {
    CLEANUP_HOOK="pkg_cleanup; member_cleanup"
}

member_cleanup() {
    rm -f /var/cache/apt/archives/hostgraph-testpkg_*.deb
    if [ "$MCASE" = divert ]; then
        dpkg-divert --quiet --local --rename --remove "$D/div.bin" > /dev/null 2>&1 || true
        rm -f "$D/div.bin.distrib"
    fi
    [ "$MCASE" != statoverride ] || dpkg-statoverride --quiet --remove "$D/so.bin" > /dev/null 2>&1 || true
    rmdir "$D" /usr/lib/hostgraph-testpkg 2>/dev/null || true
}

# member_install: 1.0 installed as the case wants it before a session;
# MEMBER_SHA: the paths' 1.0 content (path=sha lines).
member_install() {
    case $MCASE in
    divert) dpkg-divert --quiet --local --rename --add --divert "$D/div.bin.distrib" "$D/div.bin" > /dev/null ;;
    statoverride) dpkg-statoverride --quiet --update --add root root 0600 "$D/so.bin" 2> /dev/null || true ;;
    esac
    dpkg -i "$S/debs/hostgraph-testpkg_1.0_all.deb" > /dev/null
    systemctl stop hostgraph-testpkg.service
    case $MCASE in
    cap) setcap cap_net_raw+ep "$D/cap.bin" ;;
    esac
    local p
    : > "$S/sha"
    for p in $MEMBER_PATHS; do echo "$p=$(sha "$p")" >> "$S/sha"; done
    member_state > "$S/mstate.before"
}

# The case's paths: content, mode, owner, links, inode sharing, caps.
member_state() {
    local p
    for p in $MEMBER_PATHS; do
        # The names of a hard link come back as copies (a known limit).
        if [ $MCASE = hardlink ]; then echo "$p $(sha "$p") $(stat -c '%a %u %g %Y' "$p")"; else echo "$p $(sha "$p") $(stat -c '%a %u %g %h %Y' "$p")"; fi
        [ $MCASE != cap ] || echo "caps: $(getcap "$p" | sed 's/^[^ ]* //')"
    done
}

# member_session: the upgrade to 2.0 in a session (the 1.0 .deb in apt's
# cache, so session end keeps it), TX.
member_session() {
    cp "$S/debs/hostgraph-testpkg_1.0_all.deb" /var/cache/apt/archives/
    systemctl reset-failed hostgraph-testpkg.service > /dev/null 2>&1 || true
    hg --max-copy-size 1048576 -- dpkg -i --force-confold "$S/debs/hostgraph-testpkg_2.0_all.deb" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "upgrade failed"; }
    systemctl stop hostgraph-testpkg.service
    rm -f /var/cache/apt/archives/hostgraph-testpkg_1.0_all.deb
    TX=$(basename "$(txdir)")
    [ "$(dpkg-query -W -f '${Version}' hostgraph-testpkg)" = 2.0 ] || die "not upgraded"
    local p
    for p in $MEMBER_PATHS; do
        [ "$(sha "$p")" != "$(sed -n "s|^$p=||p" "$S/sha")" ] || die "$p did not change in the session"
    done
}

# member_rollback HOW [WANT_RC]: the session's rollback, by the binary
# or its rollback.sh; output in $S/rb.out.
member_rollback() {
    local rc=0 want=${2:-0}
    if [ "$1" = binary ]; then
        rb "$TX" > "$S/rb.out" 2>&1 || rc=$?
    else
        sh "$STATE/tx/$TX/rollback.sh" > "$S/rb.out" 2>&1 || rc=$?
    fi
    [ $rc = "$want" ] || { cat "$S/rb.out"; die "$1: rollback exit $rc, want $want"; }
}

# member_back HOW: every path of the case is its 1.0 self (content and
# metadata as before the session), listed as restored from the package
# archive; dpkg --verify names none of them.
member_back() {
    local p
    member_state > "$S/mstate.after"
    diff "$S/mstate.before" "$S/mstate.after" || { cat "$S/rb.out"; die "$1: the case's paths differ after the rollback"; }
    for p in $MEMBER_PATHS; do
        grep -qx "  $p  (hostgraph-testpkg 1.0)" "$S/rb.out" || { cat "$S/rb.out"; die "$1: $p not listed as from the package archive"; }
    done
    ! dpkg --verify hostgraph-testpkg | grep -q '\.bin' || { dpkg --verify hostgraph-testpkg; die "$1: dpkg --verify reports a .bin"; }
    if [ $MCASE = hardlink ]; then
        # One inode again (the second name linked to the first put back).
        [ "$(stat -c %d:%i "$D/hl1.bin")" = "$(stat -c %d:%i "$D/hl2.bin")" ] || { cat "$S/rb.out"; die "$1: hl1.bin and hl2.bin are not one inode"; }
        ! grep -q "^names of one file before the session" "$S/rb.out" || { cat "$S/rb.out"; die "$1: the names are listed as not one file"; }
    fi
    [ "$(dpkg-query -W -f '${Version}' hostgraph-testpkg)" = 1.0 ] || die "$1: not back at 1.0"
    [ -z "$(dpkg --audit 2>&1)" ] || die "$1: dpkg --audit not clean"
}

# member_case: the case through the binary and through rollback.sh, each
# from a fresh 1.0, with `show` on the binary's rollback.
member_case() {
    local how R
    member_build "$1"
    for how in binary sh; do
        # Each leg from a fresh 1.0 (a hard link's names are one file
        # again).
        dpkg --purge hostgraph-testpkg > /dev/null 2>&1 || true
        member_install
        member_session
        member_rollback $how
        member_back $how
        if [ $how = binary ]; then
            R=$(basename "$(txdir)")
            "$HG_BIN" show --state-dir "$STATE" "$R" > "$S/show.out" 2>&1 || { cat "$S/show.out"; die "show of the rollback"; }
            grep -q '^from \.deb /usr/' "$S/show.out" || { cat "$S/show.out"; die "show does not list the package archive's files"; }
        fi
    done
    echo "rb-pkg-$1 ok"
}

# member_owned: the case's file is the package's (its info/*.list names
# it as dpkg lists it: /lib/... or the diverted name), so it is one unit
# with the package's database (ownedPaths through the mapping):
#   1. changed after the session (a conflict), --skip-conflicts: left,
#      reported under its package with the repair command (binary and
#      rollback.sh);
#   2. dpkg's lock held outside, unattended: the package part is left,
#      and the file with it (as the session left it), exit 4.
member_owned() {
    local how p hold rc
    p=${MEMBER_PATHS%% *}
    for how in binary sh; do
        dpkg --purge hostgraph-testpkg > /dev/null 2>&1 || true
        member_install
        member_session
        echo "changed after the session" >> "$p"
        rc=0
        if [ $how = binary ]; then
            rb "$TX" --skip-conflicts > "$S/rb.out" 2>&1 || rc=$?
        else
            sh "$STATE/tx/$TX/rollback.sh" --skip-conflicts > "$S/rb.out" 2>&1 || rc=$?
        fi
        [ $rc = 4 ] || { cat "$S/rb.out"; die "owned $how: rollback exit $rc, want 4"; }
        grep -q "^packages: hostgraph-testpkg 1.0: 1 file skipped, not put back ($p); to repair: apt-get install --reinstall hostgraph-testpkg=1.0\$" "$S/rb.out" ||
            { cat "$S/rb.out"; die "owned $how: $p is not reported under its package"; }
        tail -c 26 "$p" | grep -q "changed after the session" || die "owned $how: the conflict was not left"
    done
    dpkg --purge hostgraph-testpkg > /dev/null 2>&1 || true
    member_install
    member_session
    after=$(sha "$p")
    python3 -c 'import fcntl,time,sys; f=open("/var/lib/dpkg/lock-frontend","w"); fcntl.lockf(f, fcntl.LOCK_EX); open(sys.argv[1],"w").close(); time.sleep(300)' "$S/held" &
    hold=$!
    for _ in $(seq 100); do [ -e "$S/held" ] && break; sleep 0.05; done
    [ -e "$S/held" ] || { kill $hold; die "owned: the lock is not held"; }
    rc=0
    rb "$TX" --unattended expired > "$S/rb.out" 2>&1 || rc=$?
    kill $hold 2>/dev/null; wait $hold 2>/dev/null || true
    rm -f "$S/held"
    [ $rc = 4 ] || { cat "$S/rb.out"; die "owned busy: exit $rc, want 4"; }
    grep -q "^packages: dpkg or apt is running (pid $hold holds /var/lib/dpkg/lock-frontend)" "$S/rb.out" || { cat "$S/rb.out"; die "owned busy: the left package part is not reported"; }
    [ "$(sha "$p")" = "$after" ] || { cat "$S/rb.out"; die "owned busy: $p was put back while the package part was left"; }
    # The rest of the rollback, once dpkg is free.
    rc=0
    rb "$TX" > "$S/rb2.out" 2>&1 || rc=$?
    [ $rc = 0 ] || [ $rc = 4 ] || { cat "$S/rb2.out"; die "owned busy: the finishing rollback exit $rc"; }
    [ "$(dpkg-query -W -f '${Version}' hostgraph-testpkg)" = 1.0 ] || die "owned busy: not back at 1.0 after the finishing rollback"
    echo "owned: conflict reported under its package (binary, sh), left with the package part when dpkg is busy"
}
