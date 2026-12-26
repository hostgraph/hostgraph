# A daemon the session started fills a directory the session created
# (docs/rollback.md -> Changes outside the session): hostgraph-testpkgd's
# unit makes /var/lib/hostgraph-testpkgd/pre.N while `systemctl start`
# runs (rule (a): born in a daemon client's run) and main.N a second after
# it returned (rule (b): its unit was started by the session and the
# directory is in the package's file list). Both are `external` events,
# attributed, with `under`; the binary and rollback.sh remove them with
# the directory. Cases: an entry added after the session (exit 3, the
# record does not name it); a daemon file changed after the session
# (forceable); a pre-session file the daemon moved in (not attributed,
# kept); application data beneath a directory the session created (kept);
# `--to 1`; a unit that fails in ExecStartPre and one that fails after it
# started (its failed state reset by the rollback); a file created in a
# created directory renamed just before a checkpoint is the session's
# (pending identities resolved first); the failed state of a unit installed
# before the session: reset only when the session left it failed.
source "$E2E/lib.sh"
setup rb-daemon-dir
EXPECT_EXTERNAL=1 # its sessions meet daemon entries on purpose
[ -d /run/systemd/system ] || skip "PID 1 is not systemd"
PKGS=$(dirname "$HG_TESTPKG_DEB")
DEB=$PKGS/hostgraph-testpkgd_1.0_all.deb
U=hostgraph-testpkgd.service
D=/var/lib/hostgraph-testpkgd
ENVF=/run/hostgraph-testpkgd.env
READY=/run/hostgraph-testpkgd.ready
LV=/var/lib/libvirt
dpkg-query -W -f '${db:Status-Status}' hostgraph-testpkgd 2> /dev/null | grep -q . && die "hostgraph-testpkgd is known to dpkg; purge it first"
[ ! -e $D ] || die "$D exists"
made_lv=
d_cleanup() {
    systemctl stop $U > /dev/null 2>&1 || true
    dpkg --purge hostgraph-testpkgd > /dev/null 2>&1 || true
    rm -rf $D $D.dpkg-new $ENVF $READY
    [ -z "$made_lv" ] || rm -rf $LV
    systemctl daemon-reload || true
    systemctl reset-failed $U > /dev/null 2>&1 || true
    return 0
}
CLEANUP_HOOK=d_cleanup

state() {
    systemctl daemon-reload
    dpkg-query -W -f '${Package} ${Version} ${db:Status-Abbrev}\n' hostgraph-testpkgd 2>&1 || true
    echo "audit: $(dpkg --audit 2>&1 | tr '\n' ' ')"
    local p
    for p in $D /usr/lib/systemd/system/$U /usr/libexec/hostgraph-testpkgd \
        /etc/systemd/system/multi-user.target.wants/$U /var/lib/dpkg/info/hostgraph-testpkgd.*; do
        [ -e "$p" ] || [ -L "$p" ] || continue
        find "$p" -printf '%p %m %u %g %y %l\n'
    done
    echo "active: $(systemctl is-active $U 2>&1 || true)"
}
# denv [VAR=VALUE...]: the daemon's settings for its next start.
denv() {
    rm -f $READY
    if [ $# -gt 0 ]; then printf '%s\n' "$@" > $ENVF; else rm -f $ENVF; fi
}
# Inside a session: until the daemon's main has made its entries.
WAIT="for i in \$(seq 100); do [ -e $READY ] && break; sleep 0.1; done; [ -e $READY ]"
# The external events of the newest transaction: "change attributed path
# under | by-or-reason".
externals() {
    python3 - "$(txdir)/events.jsonl" << 'EOF'
import json, sys
for l in open(sys.argv[1]):
    e = json.loads(l)
    if e.get("found") is None:
        continue
    print(e.get("change"), "1" if e.get("attributed") else "0", e["path"], e.get("under") or "-", "|", e.get("by") or e.get("reason") or "")
EOF
}
has_ext() {
    externals > "$S/ext.out"
    grep -q -- "$1" "$S/ext.out" || { cat "$S/ext.out"; die "$2: no external event matching: $1"; }
}
no_ext() {
    externals > "$S/ext.out"
    ! grep -q -- "$1" "$S/ext.out" || { cat "$S/ext.out"; die "$2: an external event matching: $1"; }
}
expect() {
    grep -qF -- "$1" "$S/rb.out" || { cat "$S/rb.out"; die "$2: no line: $1"; }
}
rbrun() { # rbrun binary|sh TX [ARGS...]: rc in $RC, output in $S/rb.out
    local how=$1 tx=$2
    shift 2
    RC=0
    if [ "$how" = binary ]; then
        rb "$tx" "$@" > "$S/rb.out" 2>&1 || RC=$?
    else
        sh "$STATE/tx/$(ls "$STATE/tx" | grep -- "-$tx\$")/rollback.sh" "$@" > "$S/rb.out" 2>&1 || RC=$?
    fi
}
install_session() { # a session that installs the package and waits for its daemon
    hg -- bash -c "dpkg -i $DEB > /dev/null && $WAIT" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "$1: session failed"; }
    TX=$(basename "$(txdir)")
    TX=${TX##*-}
}

state > "$S/before"

# 1. Both rules, rolled back by the binary and by rollback.sh.
for how in binary sh; do
    denv
    install_session "1 $how"
    [ -d $D/pre.1 ] && [ -f $D/main.1 ] || die "1 $how: the daemon made nothing"
    has_ext "^created 1 $D/pre.1 $D | systemctl --quiet --system start" "1 $how: pre.1 (rule a)"
    has_ext "^created 1 $D/main.1 $D | $U (started by systemctl --quiet --system start)" "1 $how: main.1 (rule b)"
    rbrun $how $TX
    [ $RC = 0 ] || { cat "$S/rb.out"; die "1 $how: rollback exit $RC"; }
    [ ! -e $D ] || { ls -la $D; die "1 $how: $D is still there"; }
    ! systemctl is-active --quiet $U || die "1 $how: the service still runs"
    state | diff "$S/before" - || die "1 $how: not as before"
done

# 2. An entry added after the session: the record does not name it.
for how in binary sh; do
    denv
    install_session "2 $how"
    echo later > $D/late
    rbrun $how $TX
    [ $RC = 3 ] || { cat "$S/rb.out"; die "2 $how: exit $RC, want 3"; }
    expect "directory holds late, which the session's record does not name (kept)" "2 $how"
    [ -f $D/main.1 ] || die "2 $how: a conflict changed something"
    rm $D/late
    rbrun $how $TX
    [ $RC = 0 ] || { cat "$S/rb.out"; die "2 $how: second rollback exit $RC"; }
    state | diff "$S/before" - || die "2 $how: not as before"
done

# 3. A file the daemon made, changed after the session: forceable.
denv
install_session 3
echo more >> $D/main.1
rbrun binary $TX
[ $RC = 3 ] || { cat "$S/rb.out"; die "3: exit $RC, want 3"; }
grep -q "$D/main.1 .*\[CONFLICT: content changed after the session" "$S/rb.out" || { cat "$S/rb.out"; die "3: no forceable conflict"; }
rbrun binary $TX --force
[ $RC = 0 ] || { cat "$S/rb.out"; die "3: --force exit $RC"; }
state | diff "$S/before" - || die "3: not as before"

# 4. A file made before the session that the daemon moves in: born before
# the session, never attributed; the directory stays with it.
for how in binary sh; do
    echo old > "$S/moved-in"
    denv "MOVE_IN=$S/moved-in"
    install_session "4 $how"
    [ -f $D/moved-in ] || die "4 $how: not moved in"
    has_ext "^created 0 $D/moved-in $D | born before the session started" "4 $how"
    rbrun $how $TX
    [ $RC = 3 ] || { cat "$S/rb.out"; die "4 $how: exit $RC, want 3"; }
    expect "directory holds moved-in, made outside the session and not attributed to it (kept)" "4 $how"
    rbrun $how $TX --skip-conflicts
    [ $RC = 4 ] || { cat "$S/rb.out"; die "4 $how: --skip-conflicts exit $RC, want 4"; }
    # Kept at its name at the session's end, not dpkg's temporary one
    # (a reinstall would delete that tree: docs/notes.md).
    [ ! -e $D.dpkg-new ] && [ "$(ls -A $D)" = moved-in ] || { ls -la $D $D.dpkg-new || true; die "4 $how: want $D with moved-in alone"; }
    rm -rf $D
    state | diff "$S/before" - || die "4 $how: not as before"
done

# 5. Application data beneath a directory the session created: excluded
# from the walk, kept (the package is installed before the session).
if [ ! -e $LV ]; then
    made_lv=1
    denv
    dpkg -i $DEB > /dev/null 2>&1 || die "5: install failed"
    for i in $(seq 100); do [ -e $READY ] && break; sleep 0.1; done
    systemctl stop $U
    denv "APPDATA=$LV/images"
    hg -- bash -c "mkdir $LV && systemctl restart $U && $WAIT" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "5: session failed"; }
    TX=$(basename "$(txdir)")
    TX=${TX##*-}
    [ -f $LV/images/disk.img ] || die "5: no application data"
    no_ext "$LV/images" "5"
    rbrun binary $TX
    [ $RC = 3 ] || { cat "$S/rb.out"; die "5: exit $RC, want 3"; }
    expect "directory holds images, which the session's record does not name (kept)" "5"
    rbrun binary $TX --skip-conflicts
    [ $RC = 4 ] || { cat "$S/rb.out"; die "5: --skip-conflicts exit $RC, want 4"; }
    [ -f $LV/images/disk.img ] || die "5: application data removed"
    rm -rf $LV
    made_lv=
    systemctl stop $U
    dpkg --purge hostgraph-testpkgd > /dev/null 2>&1 || die "5: purge failed"
    systemctl reset-failed $U > /dev/null 2>&1 || true
    state | diff "$S/before" - || die "5: not as before"
else
    echo "5: skipped ($LV exists)"
fi

# 6. --to 1: what the daemon made before the checkpoint stays, what its
# restart after it made goes; then the full rollback.
denv
hg -- bash -c "dpkg -i $DEB > /dev/null && $WAIT && $HG_BIN checkpoint mid && rm -f $READY && systemctl restart $U && $WAIT" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "6: session failed"; }
TX=$(basename "$(txdir)")
TX=${TX##*-}
has_ext "^created 1 $D/main.1 $D | $U (started by" "6: main.1"
has_ext "^created 1 $D/pre.2 $D | systemctl restart $U" "6: pre.2"
has_ext "^created 1 $D/main.2 $D | $U (started by systemctl restart $U)" "6: main.2"
pycheck << 'PY'
ext = {e['path'].rsplit('/', 1)[1]: e for e in tx.events if e.get('op') == 'external'}
cp = next(e['seq'] for e in tx.events if e['op'] == 'checkpoint')
assert ext['pre.1']['seq'] < cp and ext['main.1']['seq'] < cp, ext
assert ext['pre.2']['seq'] > cp and ext['main.2']['seq'] > cp, ext
assert ext['main.1']['found'] == 'checkpoint' and ext['main.2']['found'] == 'end', ext
# Each reported once: the end's walk does not report the checkpoint's again.
assert sum(1 for e in tx.events if e.get('op') == 'external') == 4, ext
PY
rbrun binary $TX --to 1
[ $RC = 0 ] || { cat "$S/rb.out"; die "6: --to 1 exit $RC"; }
[ -d $D/pre.1 ] && [ -f $D/main.1 ] || die "6: --to 1 removed what was there at the checkpoint"
[ ! -e $D/pre.2 ] && [ ! -e $D/main.2 ] || { ls -la $D; die "6: --to 1 left what came after the checkpoint"; }
rbrun binary $TX
[ $RC = 0 ] || { cat "$S/rb.out"; die "6: full rollback after --to 1: exit $RC"; }
state | diff "$S/before" - || die "6: not as before"

# not_failed CASE: systemd no longer lists the unit as failed.
not_failed() {
    ! systemctl is-failed --quiet $U || die "$1: $U is still failed"
    ! systemctl list-units --failed --plain --no-legend 2>/dev/null | grep -qF $U || die "$1: $U listed as failed"
}
RESET="units: reset the failed state of $U (failed during the session)"

# 7. A unit that fails: in ExecStartPre (after its entry: rule (a)), and
# after it started (its entry: rule (b), the unit failed). Its unit file
# goes: the rollback resets its failed state (else systemd keeps it as
# `not-found failed`); fail=pre by the binary, fail=main by rollback.sh.
for fail in pre main; do
    how=binary
    [ $fail = pre ] || how=sh
    denv FAIL=$fail
    if [ $fail = pre ]; then
        hg -- bash -c "dpkg -i $DEB > /dev/null" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "7 $fail: session failed"; }
    else
        hg -- bash -c "dpkg -i $DEB > /dev/null && $WAIT && sleep 0.5" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "7 $fail: session failed"; }
    fi
    TX=$(basename "$(txdir)")
    TX=${TX##*-}
    has_ext "^created 1 $D/pre.1 $D |" "7 $fail: pre.1"
    [ $fail = pre ] || has_ext "^created 1 $D/main.1 $D | $U (started by" "7 $fail: main.1"
    [ "$(systemctl is-active $U || true)" = failed ] || die "7 $fail: the unit did not fail"
    rbrun $how $TX --dry-run
    expect "units: reset-failed $U (failed during the session)" "7 $fail $how: dry run"
    rbrun $how $TX
    [ $RC = 0 ] || { cat "$S/rb.out"; die "7 $fail: rollback exit $RC"; }
    expect "$RESET" "7 $fail $how"
    not_failed "7 $fail $how"
    state | diff "$S/before" - || die "7 $fail: not as before"
done

# 8. Pending identities: a file made in a directory the session created,
# the directory renamed, a checkpoint at once (in the risk zone and
# outside it): nothing is outside the session.
for dir in "$S/w" "$E/w"; do
    hg -- bash -c "mkdir $dir.tmp && echo x > $dir.tmp/f && mv $dir.tmp $dir && $HG_BIN checkpoint now" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "8: session failed"; }
    externals > "$S/ext.out"
    [ ! -s "$S/ext.out" ] || { cat "$S/ext.out"; die "8 $dir: the session's own file taken for an outside one"; }
    rm -rf "$dir"
done
# 9. The package installed before the session (its unit file stays):
#   a. not failed before, the session starts it and it fails: reset;
#   b. failed before the session already: left failed;
#   c. fine at the session's end, failed after it: the session started it
#      (it named it), so reset; inactive before, so not started.
denv
dpkg -i $DEB > /dev/null 2>&1 || die "9: install failed"
for i in $(seq 100); do [ -e $READY ] && break; sleep 0.1; done
systemctl stop $U
for how in binary sh; do
    # a.
    denv FAIL=pre
    hg -- bash -c "systemctl start $U || true" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "9a $how: session failed"; }
    TX=$(basename "$(txdir)")
    TX=${TX##*-}
    systemctl is-failed --quiet $U || die "9a $how: the unit did not fail"
    rbrun $how $TX
    [ $RC = 0 ] || { cat "$S/rb.out"; die "9a $how: rollback exit $RC"; }
    expect "$RESET" "9a $how"
    not_failed "9a $how"
    # The binary logs it like its other systemctl calls (an `exec` event
    # in the rollback transaction, the newest one).
    [ $how = sh ] || grep -q '"op":"exec".*"argv":\[[^]]*"reset-failed","'"$U"'"' "$(txdir)/events.jsonl" || die "9a: no exec event of reset-failed"
    # b.
    systemctl start $U 2> /dev/null && die "9b: the unit did not fail"
    hg -- bash -c "systemctl start $U || true" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "9b $how: session failed"; }
    TX=$(basename "$(txdir)")
    TX=${TX##*-}
    rbrun $how $TX
    [ $RC = 0 ] || { cat "$S/rb.out"; die "9b $how: rollback exit $RC"; }
    ! grep -q "reset" "$S/rb.out" || { cat "$S/rb.out"; die "9b $how: reset a failure from before the session"; }
    systemctl is-failed --quiet $U || die "9b $how: the failure from before the session is gone"
    systemctl reset-failed $U
    # c.
    denv
    hg -- bash -c "systemctl start $U && $WAIT" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "9c $how: session failed"; }
    TX=$(basename "$(txdir)")
    TX=${TX##*-}
    denv FAIL=pre
    systemctl restart $U 2> /dev/null && die "9c: the unit did not fail"
    rbrun $how $TX
    [ $RC = 0 ] || { cat "$S/rb.out"; die "9c $how: rollback exit $RC"; }
    expect "units: reset the failed state of $U (named by the session, failed after it)" "9c $how"
    not_failed "9c $how"
    ! systemctl is-active --quiet $U || die "9c $how: started, though inactive before the session"
done
denv
dpkg --purge hostgraph-testpkgd > /dev/null 2>&1 || die "9: purge failed"
rm -rf $D
systemctl daemon-reload
state | diff "$S/before" - || die "9: not as before"

denv
rm -f "$S/moved-in"
