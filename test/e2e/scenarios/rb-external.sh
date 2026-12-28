# Risk zone (phase 2 step 14, docs/rollback.md -> Changes outside the
# session). What PID 1 writes in /etc for the session's systemctl comes
# back with the session: a `systemctl set-property` drop-in in
# /etc/systemd/system.control (created, and replaced over one that was
# there before), attributed to the step that ran systemctl; the property
# is as before after the rollback. A unit link PID 1 makes (`enable`) is
# left to the unit step. A write in /etc by a process outside the session
# while no daemon client runs is reported and left; one made by another
# transaction while a daemon client runs is that transaction's, never
# attributed. A checkpoint: `--to 1` keeps what changed before it.
# A unit link is the unit part's to report, whoever made or removed it: it is
# in no list of changes outside the session, of `rollback` and `show`, text and
# JSON; a regular unit file is, and `blame` of the link answers (7). The unit
# part names those it does not judge too: changed after the session's command
# ended (8), or no unit plan at all (9).
# The pre-copy's tar extracts with `tar --xattrs`.
source "$E2E/lib.sh"
setup rb-external
EXPECT_EXTERNAL=1   # its sessions meet outside changes on purpose (cleanup: stray-externals)
[ -d /run/systemd/system ] || skip "PID 1 is not systemd"
U=hgt-rbx
UD=/usr/local/lib/systemd/system
CTL=/etc/systemd/system.control
DROP=$CTL/$U-a.service.d/50-CPUWeight.conf
made_ud= made_parent= made_ctl=
[ -d $UD ] || made_ud=1
[ -d ${UD%/*} ] || made_parent=1
[ -d $CTL ] || made_ctl=1
ext_cleanup() {
    for x in a slow b c m d; do
        rm -f /run/systemd/system/$U-$x.service
        systemctl stop $U-$x.service > /dev/null 2>&1 || true
        systemctl disable $U-$x.service > /dev/null 2>&1 || true
        systemctl revert $U-$x.service > /dev/null 2>&1 || true
    done
    rm -rf $CTL/$U-* /run/systemd/system.control/$U-*
    rm -f $UD/$U-*.service /etc/systemd/system/$U-*.service
    [ -z "$made_ctl" ] || rmdir $CTL 2> /dev/null || true
    [ -z "$made_ud" ] || rmdir $UD 2> /dev/null || true
    [ -z "$made_parent" ] || rmdir ${UD%/*} 2> /dev/null || true
    systemctl daemon-reload || true
    systemctl reset-failed > /dev/null 2>&1 || true
    return 0
}
CLEANUP_HOOK=ext_cleanup
weight() { systemctl show -p CPUWeight --value $U-a.service; }
expect() {
    grep -qF -- "$1" "$S/rb.out" || { cat "$S/rb.out"; die "$2: no line: $1"; }
}
# The external events of the newest transaction, one line each:
# "change attributed for path".
externals() {
    python3 - "$(txdir)/events.jsonl" << 'EOF'
import json, sys
for l in open(sys.argv[1]):
    e = json.loads(l)
    if e.get("found") is None:
        continue
    print(e.get("change"), "1" if e.get("attributed") else "0", e["op"], e["path"], "|", e.get("reason") or e.get("by") or "")
EOF
}
has_ext() {
    externals > "$S/ext.out"
    grep -q -- "$1" "$S/ext.out" || { cat "$S/ext.out"; die "$2: no external event matching: $1"; }
}

prepare() {
    ext_cleanup
    mkdir -p $UD
    printf '[Unit]\nDescription=Hostgraph e2e risk zone\n[Service]\nExecStart=/bin/sleep infinity\n[Install]\nWantedBy=multi-user.target\n' > $UD/$U-a.service
    # A daemon client that runs a while (its start waits for the oneshot).
    printf '[Unit]\nDescription=Hostgraph e2e slow start\n[Service]\nType=oneshot\nExecStart=/bin/sleep 3\n' > $UD/$U-slow.service
    systemctl daemon-reload
    systemctl start $U-a.service
    echo orig > "$E/outside.conf"
    echo orig > "$E/conc.conf"
}

# 1. A drop-in PID 1 creates, a link it makes, a write outside the session.
prepare
W0=$(weight)
rm -f "$S/ready" "$S/written"
( while [ ! -e "$S/ready" ]; do sleep 0.05; done; echo outside > "$E/outside.conf"; touch "$S/written" ) &
WRITER=$!
hg -- bash -c "
    systemctl enable $U-a.service 2> /dev/null &&
    systemctl set-property $U-a.service CPUWeight=77 &&
    sleep 0.2 && touch '$S/ready' &&
    while [ ! -e '$S/written' ]; do sleep 0.05; done" > "$S/session.out" 2>&1 ||
    { cat "$S/session.out"; die "session 1 failed"; }
wait $WRITER
[ "$(weight)" = 77 ] || die "set-property did not apply ($(weight))"
TX=$(basename "$(txdir)")
has_ext "^created 1 external $DROP | systemctl set-property" "drop-in"
has_ext "^created 0 external /etc/systemd/system/multi-user.target.wants/$U-a.service | a unit link" "enable link"
has_ext "^modified 0 external $E/outside.conf | no daemon client" "outside write"
[ -d "$(txdir)/risk" ] && [ -s "$(txdir)/risk/0.manifest.jsonl" ] || die "no risk-zone manifest"
[ ! -e "$(txdir)/risk/0.tar" ] || die "the pre-copy's tar is still there after the session ended"
python3 -c "import json,sys; m=json.load(open(sys.argv[1])); z=m['risk_zone'][0]; assert z['zone']=='/etc' and z['files']>0, z" "$(txdir)/meta.json" || die "meta.json risk_zone"
"$HG_BIN" show --files --state-dir "$STATE" "$TX" > "$S/show.out" 2>&1 || { cat "$S/show.out"; die "show failed"; }
grep -qF "changed outside the session (rollback leaves them)" "$S/show.out" || { cat "$S/show.out"; die "show: no outside block"; }
grep -qF "$E/outside.conf" "$S/show.out" || { cat "$S/show.out"; die "show: outside.conf not listed"; }
rc=0
rb "$TX" > "$S/rb.out" 2>&1 || rc=$?
[ $rc = 0 ] || { cat "$S/rb.out"; die "rollback 1: exit $rc"; }
expect "units: disabled $U-a.service (enabled by the session)" "rollback 1"
expect "changed outside the session, left as it is:" "rollback 1"
expect "$E/outside.conf" "rollback 1"
[ ! -e $DROP ] || die "the drop-in is still there"
[ ! -e $CTL/$U-a.service.d ] || die "the drop-in's directory is still there"
[ "$(weight)" = "$W0" ] || die "CPUWeight is $(weight), not $W0 as before"
systemctl is-enabled --quiet $U-a.service && die "a is still enabled"
[ "$(cat "$E/outside.conf")" = outside ] || die "the outside write was rolled back"

# 2. A drop-in replaced over one that existed before (PID 1 writes a temp
#    and renames it): the old content comes back.
prepare
systemctl set-property $U-a.service CPUWeight=50
SUM=$(sha $DROP)
hg -- systemctl set-property $U-a.service CPUWeight=60 > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "session 2 failed"; }
[ "$(weight)" = 60 ] || die "set-property 60 did not apply"
TX=$(basename "$(txdir)")
has_ext "^removed 1 external $DROP " "replace: removal half"
has_ext "^created 1 external $DROP " "replace: creation half"
rc=0
rb "$TX" > "$S/rb.out" 2>&1 || rc=$?
[ $rc = 0 ] || { cat "$S/rb.out"; die "rollback 2: exit $rc"; }
[ "$(sha $DROP)" = "$SUM" ] || die "the drop-in is not as before"
[ "$(weight)" = 50 ] || die "CPUWeight is $(weight), not 50"

# 3. A checkpoint: --to 1 keeps the property set before it; the full
#    rollback puts the one from before the session back.
hg -- bash -c "systemctl set-property $U-a.service CPUWeight=70 && '$HG_BIN' checkpoint one && systemctl set-property $U-a.service CPUWeight=80" > "$S/session.out" 2>&1 ||
    { cat "$S/session.out"; die "session 3 failed"; }
TX=$(basename "$(txdir)")
has_ext "external $DROP | systemctl set-property $U-a.service CPUWeight=70" "checkpoint: before it"
grep -q '"found":"checkpoint"' "$(txdir)/events.jsonl" || die "no external found at the checkpoint"
rc=0
rb "$TX" --to 1 > "$S/rb.out" 2>&1 || rc=$?
[ $rc = 0 ] || { cat "$S/rb.out"; die "rollback --to 1: exit $rc"; }
[ "$(weight)" = 70 ] || die "--to 1: CPUWeight is $(weight), not 70"
rc=0
rb "$TX" > "$S/rb.out" 2>&1 || rc=$?
[ $rc = 0 ] || { cat "$S/rb.out"; die "rollback 3: exit $rc"; }
[ "$(sha $DROP)" = "$SUM" ] || die "3: the drop-in is not as before"
[ "$(weight)" = 50 ] || die "3: CPUWeight is $(weight), not 50"

# 4. Another transaction writes in /etc while a daemon client of this one
#    runs: never attributed here (it is the other one's to roll back).
prepare
rm -f "$S/started"
hg -- bash -c "touch '$S/started'; systemctl start $U-slow.service" > "$S/session.out" 2>&1 &
SESS=$!
while [ ! -e "$S/started" ]; do sleep 0.05; done
sleep 1
hg -- sh -c "echo other > '$E/conc.conf'" > "$S/other.out" 2>&1 || { cat "$S/other.out"; die "the other session failed"; }
OTHER=$(basename "$(txdir)")
wait $SESS || { cat "$S/session.out"; die "session 4 failed"; }
TX=$(ls -d "$STATE"/tx/* | LC_ALL=C sort | grep -v "$OTHER" | tail -n 1)
TX=$(basename "$TX")
python3 - "$STATE/tx/$TX/events.jsonl" "$OTHER" "$E/conc.conf" << 'EOF' || die "concurrent: wrong attribution"
import json, sys
log, other, path = sys.argv[1:]
evs = [json.loads(l) for l in open(log)]
ext = [e for e in evs if e.get("found") and e.get("path") == path]
assert ext, "no external event for %s" % path
for e in ext:
    assert not e.get("attributed"), e
    assert other in (e.get("reason") or ""), e
EOF
rc=0
rb "$TX" > "$S/rb.out" 2>&1 || rc=$?
[ $rc = 0 ] || { cat "$S/rb.out"; die "rollback 4: exit $rc"; }
[ "$(cat "$E/conc.conf")" = other ] || die "the other transaction's write was rolled back by this one"
rc=0
rb "$OTHER" > "$S/rb.out" 2>&1 || rc=$?
[ $rc = 0 ] || { cat "$S/rb.out"; die "rollback of the other: exit $rc"; }
[ "$(cat "$E/conc.conf")" = orig ] || die "the other transaction's rollback did not put conc.conf back"

# 4b. The same, and the other's log cannot be read when this session ends:
#     what it logged is not known, so the change is recorded and not
#     attributed; the reason names the file.
prepare
rm -f "$S/started"
hg -- bash -c "touch '$S/started'; systemctl start $U-slow.service" > "$S/session.out" 2>&1 &
SESS=$!
while [ ! -e "$S/started" ]; do sleep 0.05; done
sleep 1
hg -- sh -c "echo other > '$E/conc.conf'" > "$S/other.out" 2>&1 || { cat "$S/other.out"; die "4b: the other session failed"; }
OTHER=$(basename "$(txdir)")
mv "$STATE/tx/$OTHER/events.jsonl" "$STATE/tx/$OTHER/events.jsonl.aside"
ln -s events.jsonl "$STATE/tx/$OTHER/events.jsonl"
wait $SESS || { cat "$S/session.out"; die "session 4b failed"; }
mv -f "$STATE/tx/$OTHER/events.jsonl.aside" "$STATE/tx/$OTHER/events.jsonl"
TX=$(ls -d "$STATE"/tx/* | LC_ALL=C sort | grep -v "$OTHER" | tail -n 1)
python3 - "$TX/events.jsonl" "$OTHER" "$E/conc.conf" << 'EOF' || die "4b: attributed although the other's log could not be read"
import json, sys
log, other, path = sys.argv[1:]
ext = [e for e in map(json.loads, open(log)) if e.get("found") and e.get("path") == path]
assert ext, "no external event for %s" % path
for e in ext:
    assert not e.get("attributed"), e
    assert other + "/events.jsonl cannot be read" in (e.get("reason") or ""), e
EOF
echo orig > "$E/conc.conf"
echo "4b: another transaction's log unreadable at the end: recorded, not attributed"

# 6. A crashed session (its supervisor killed): no rescan ran at the end.
#    The rollback compares the zone with the pre-copy the session left
#    (its tar kept) and reports what differs, restoring none of it. An
#    attributed external a checkpoint logged before the crash is in the
#    log like any other event: rolled back with it.
prepare
systemctl set-property $U-a.service CPUWeight=50
SUM=$(sha $DROP)
rm -f "$S/ready" "$E/outside2.conf"
hg -- bash -c "systemctl set-property $U-a.service CPUWeight=90 && '$HG_BIN' checkpoint c && systemctl enable $U-a.service && echo sess > '$E/sess.conf' && touch '$S/ready' && exec sleep 120" > "$S/session.out" 2>&1 &
BG=$!
while [ ! -e "$S/ready" ]; do sleep 0.05; done
echo outside2 > "$E/outside2.conf"
TX=$(basename "$(txdir)")
SPID=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1]))['supervisor']['pid'])" "$STATE/tx/$TX/meta.json")
kill -9 "$SPID"
for c in /sys/fs/cgroup/hostgraph/*/; do [ -d "$c" ] && echo 1 > "$c/cgroup.kill" 2> /dev/null; done
wait $BG 2> /dev/null || true
for c in /sys/fs/cgroup/hostgraph/*/; do [ -d "$c" ] && rmdir "$c" 2> /dev/null; done
grep -q '"found":"checkpoint"' "$STATE/tx/$TX/events.jsonl" || die "crashed: no external found at the checkpoint"
[ -e "$STATE/tx/$TX/risk/0.tar" ] || die "crashed: the pre-copy's tar is gone"
# --force: the session's last event (the ready file) cannot be told from
# a change after it (a crashed session); the outside write is never in
# the plan, only reported.
rc=0
rb "$TX" --force > "$S/rb.out" 2>&1 || rc=$?
cat "$S/rb.out"
[ $rc = 0 ] || die "rollback 6 (crashed): exit $rc"
expect "changed outside the session, left as it is:" "rollback 6"
expect "$E/outside2.conf" "rollback 6"
expect "units: disabled $U-a.service (enabled by the session)" "rollback 6"
! grep -qF "multi-user.target.wants/$U-a.service" "$S/rb.out" || bad "6: the session's unit link is listed as changed outside it"
[ "$(cat "$E/outside2.conf")" = outside2 ] || die "crashed: the outside write was rolled back"
[ ! -e "$E/sess.conf" ] || die "crashed: the session's own file is still there"
[ "$(sha $DROP)" = "$SUM" ] || die "crashed: the drop-in the checkpoint logged is not as before"
[ -e "$STATE/tx/$TX/risk/0.tar" ] || die "crashed: the rollback removed the pre-copy's tar"
rm -f "$E/outside2.conf"

# 7. The session enables a and disables b; somebody else enables c, masks m
#    and changes the regular unit file d.
prepare
for x in b c m; do sed "s/risk zone/$x/" $UD/$U-a.service > $UD/$U-$x.service; done
sed "s/risk zone/d/" $UD/$U-a.service > /etc/systemd/system/$U-d.service
systemctl daemon-reload
systemctl enable $U-b.service 2> /dev/null
rm -f "$S/ready" "$S/written"
( while [ ! -e "$S/ready" ]; do sleep 0.05; done
  systemctl enable $U-c.service; systemctl mask $U-m.service; echo "# other" >> /etc/systemd/system/$U-d.service; touch "$S/written" ) > /dev/null 2>&1 &
WRITER=$!
hg -- bash -c "systemctl enable $U-a.service; systemctl disable $U-b.service; sleep 0.2; touch '$S/ready'; while [ ! -e '$S/written' ]; do sleep 0.05; done" > "$S/session.out" 2>&1 ||
    { cat "$S/session.out"; die "session 7 failed"; }
wait $WRITER
TX=$(basename "$(txdir)")
W=/etc/systemd/system/multi-user.target.wants
LINKS="$W/$U-a.service $W/$U-b.service $W/$U-c.service /etc/systemd/system/$U-m.service"
for l in $LINKS; do has_ext " 0 external $l |" "7"; done
# in_lists WHAT < JSON: `outside` has the unit file d, and no link.
in_lists() {
    python3 -c "
import json, sys
p = [x['path'] for x in json.load(sys.stdin)['outside']]
links = '$LINKS'.split()
bad = [x for x in p if x in links]
sys.exit(('links listed: %s' % bad) if bad else 0 if '/etc/systemd/system/$U-d.service' in p else 'the unit file d is not listed: %s' % p)" || bad "7 $1"
}
no_links() { # WHAT FILE: the block of outside changes names d and no link
    sed -n '/^changed outside the session/,/^[^ ]*$/p' "$2" > "$S/block"
    for l in $LINKS; do ! grep -qF "$l" "$S/block" || bad "7 $1: $l is listed"; done
    grep -qF "/etc/systemd/system/$U-d.service" "$S/block" || { bad "7 $1: the unit file d is not listed"; cat "$2"; }
}
units_named() { # WHAT: the unit part names each of the four
    for x in a b c m; do grep -qE "^ *units: .*$U-$x\\.service" "$S/rb.out" || { bad "7 $1: the units do not name $x"; grep units: "$S/rb.out"; }; done
}
"$HG_BIN" show --files --state-dir "$STATE" "$TX" > "$S/show.out" 2>&1; no_links "show --files" "$S/show.out"
"$HG_BIN" show --json --state-dir "$STATE" "$TX" | in_lists "show --json"
"$HG_BIN" show --state-dir "$STATE" "$TX" > "$S/show.out" 2>&1
grep -q '^outside  1 path changed outside the session' "$S/show.out" || { bad "7 show: not 1 path"; cat "$S/show.out"; }
for l in $LINKS; do
    "$HG_BIN" blame --state-dir "$STATE" "$l" > "$S/blame.out" 2>&1
    grep -qE '(created|removed) outside the session' "$S/blame.out" || { bad "7 blame $l"; cat "$S/blame.out"; }
done
rb "$TX" --dry-run --json 2> /dev/null | in_lists "--dry-run --json"
for w in "--dry-run --no-units" --dry-run ""; do
    rb "$TX" $w > "$S/rb.out" 2>&1 || bad "7 rollback $w: exit $?"
    no_links "rollback $w" "$S/rb.out"
    case $w in *--no-units*) expect "not done: --no-units" "7" ;; *) units_named "rollback $w" ;; esac
done
[ "$(systemctl is-enabled $U-a.service $U-b.service $U-c.service $U-m.service 2> /dev/null | paste -sd ' ')" = "disabled enabled enabled masked" ] || bad "7: $(systemctl is-enabled $U-a.service $U-b.service $U-c.service $U-m.service 2>&1 | paste -sd ' ')"
grep -q "# other" /etc/systemd/system/$U-d.service || bad "7: the unit file d was rolled back"
# `show` counts the units that somebody else changed as theirs.
grep -qE "^units .*$U-c" "$S/show.out" && bad "7 show: c is among the session's units: $(grep ^units "$S/show.out")"
grep -qE "others? changed, the session did not name" "$S/show.out" || bad "7 show: nothing says that others changed units: $(grep ^units "$S/show.out")"

# 8. As 7, after the session's command has ended and while a process it left
#    runs: the units are judged by the end of the command, so no action names c
#    and m. The unit part names both, and leaves them.
prepare
for x in b c m; do sed "s/risk zone/$x/" $UD/$U-a.service > $UD/$U-$x.service; done
systemctl daemon-reload
hg -- bash -c "systemctl enable $U-a.service; (exec > /dev/null 2>&1 < /dev/null; sleep 4) &" > "$S/session.out" 2>&1 &
BG=$!
for _ in $(seq 100); do T=$(txdir 2> /dev/null) && [ -e "$T/systemd-left.txt" ] && break; sleep 0.05; done
systemctl enable $U-c.service 2> /dev/null
systemctl mask $U-m.service 2> /dev/null
wait $BG
TX=$(basename "$T")
for w in --dry-run ""; do
    rb "$TX" $w > "$S/rb.out" 2>&1 || bad "8 rollback $w: exit $?"
    for x in c m; do grep -qE "^ *units: $U-$x\.service: left as it is, created outside the session" "$S/rb.out" || { bad "8 rollback $w: no line for $x"; cat "$S/rb.out"; }; done
    grep -qE "^ *units: $U-a\.service: left as it is" "$S/rb.out" && bad "8 rollback $w: a is named as left"
    grep -qE "^ *units: disabled? $U-a\.service" "$S/rb.out" || bad "8 rollback $w: a is not disabled"
done
[ "$(systemctl is-enabled $U-a.service $U-c.service $U-m.service 2> /dev/null | paste -sd ' ')" = "disabled enabled masked" ] || bad "8: $(systemctl is-enabled $U-a.service $U-c.service $U-m.service 2>&1 | paste -sd ' ')"

# 9. PID 1 is not systemd (/run/systemd hidden): no unit plan, and the links the
#    session made are still named.
prepare
for x in b c m; do sed "s/risk zone/$x/" $UD/$U-a.service > $UD/$U-$x.service; done
systemctl daemon-reload
hg -- bash -c "systemctl enable $U-b.service; echo x > $E/f9" > "$S/session.out" 2>&1 || die "session 9 failed"
TX=$(basename "$(txdir)")
for w in --dry-run ""; do
    unshare -m sh -c "mount -t tmpfs none /run/systemd && '$HG_BIN' rollback --state-dir '$STATE' '$TX' $w" > "$S/rb.out" 2>&1 || bad "9 rollback $w: exit $?"
    grep -qE "^ *units: $U-b\.service: left as it is, PID 1 is not systemd" "$S/rb.out" || { bad "9 rollback $w: no line for b"; cat "$S/rb.out"; }
done

# 10. A unit with Alias=: `enable` makes both links, the rollback takes both, and
#     says of neither that it is left.
prepare
sed "s/risk zone/alias/; /^WantedBy=/a Alias=$U-n.service" $UD/$U-a.service > $UD/$U-b.service
systemctl daemon-reload
hg -- systemctl enable $U-b.service > "$S/session.out" 2>&1 || die "session 10 failed"
[ -L /etc/systemd/system/$U-n.service ] || die "10: no alias link"
TX=$(basename "$(txdir)")
for w in --dry-run ""; do
    rb "$TX" $w > "$S/rb.out" 2>&1 || bad "10 rollback $w: exit $?"
    ! grep -q "left as it is" "$S/rb.out" || { bad "10 rollback $w: a link is named as left"; grep units: "$S/rb.out"; }
done
[ ! -L /etc/systemd/system/$U-n.service ] && [ ! -L $W/$U-b.service ] || bad "10: a link is still there"
no_bad

# 5. The pre-copy's tar extracts with tar --xattrs (a crashed session
#    keeps it): xattrs, nanosecond times, a long path.
mkdir -p "$S/zone/$(printf 'd%.0s' $(seq 1 60))" "$S/out" "$S/x"
LONG="$S/zone/$(printf 'd%.0s' $(seq 1 60))/$(printf 'f%.0s' $(seq 1 70))"
echo long > "$LONG"
echo hello > "$S/zone/a.txt"
touch -d '2026-01-02 03:04:05.123456789' "$S/zone/a.txt"
setfattr -n user.hgt -v value "$S/zone/a.txt" 2> /dev/null || setfattr -n trusted.hgt -v value "$S/zone/a.txt"
ln -s a.txt "$S/zone/link"
"$HG_BIN" _risk-zone precopy "$S/zone" "$S/out" > /dev/null || die "_risk-zone precopy failed"
"$HG_BIN" _risk-zone rescan "$S/zone" "$S/out" > "$S/rescan.out" || die "_risk-zone rescan failed"
[ "$(cat "$S/rescan.out")" = "hashed 0" ] || { cat "$S/rescan.out"; die "rescan of an unchanged tree"; }
(cd "$S/x" && tar --xattrs --xattrs-include='*' -xf "$S/out/0.tar") || die "tar --xattrs -xf failed"
X="$S/x/${S#/}/zone"
diff -r "$S/zone" "$X" > /dev/null || die "the extracted tree differs"
[ "$(stat -c %y "$X/a.txt")" = "$(stat -c %y "$S/zone/a.txt")" ] || die "mtime with nanoseconds not kept"
getfattr -d -m - "$X/a.txt" 2> /dev/null | grep -q 'hgt="value"' || die "xattr not extracted"
[ "$(readlink "$X/link")" = a.txt ] || die "symlink not extracted"
echo "rb-external ok"
