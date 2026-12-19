# The boot split without a reboot (phase 3 step 5; docs/rollback.md ->
# Recovery at boot). An unattended rollback (D17) interrupted before its
# first action (before-units), as a crash leaves it:
# 1. `recover --boot` runs the early part: the files go back; a unit the
#    session enabled (PID 1's links) whose file the rollback removes loses
#    its links as files (logged, no `systemctl disable`: it fails without
#    the file on systemd 255); the marker stays; marks `early` (done) and
#    `files_done` (this boot). Run again in the same boot it is skipped;
#    `recover --late` finishes the rollback and removes the marker. Of
#    two services using a restored file, the one that ran before the
#    early part is restarted by the late part, the one started after it
#    is not. A file rewritten with its original content between the parts
#    is done (times left). The rollback of the rollback puts the link and
#    the unit back.
# 2. The retry rule: an attempt that timed out at another boot is not run
#    early; one without an outcome is retried once, then skipped.
# 3. The early part's time runs out (`--test-early-steps`): outcome
#    timeout, no files_done (recorded in meta.json `test`); the late part
#    puts back the rest.
# 4. A file the early part put back whose content changes before the late
#    part: left as it is, "changed after the rollback put it back", exit 4.
source "$E2E/lib.sh"
setup rb-bootsplit
[ -d /run/systemd/system ] || skip "PID 1 is not systemd"
PD=/var/lib/hostgraph/pending
U=hgt-split
UD=/usr/local/lib/systemd/system
made_ud=
[ -d $UD ] || made_ud=1
split_cleanup() {
    systemctl disable $U.service > /dev/null 2>&1 || true
    systemctl stop $U-a.service $U-b.service > /dev/null 2>&1 || true
    rm -f $UD/$U.service $UD/$U-a.service $UD/$U-b.service /etc/systemd/system/multi-user.target.wants/$U.service
    [ -z "$made_ud" ] || rmdir $UD 2> /dev/null || true
    systemctl daemon-reload || true
    for f in $PD/*; do grep -qx "state_dir=$(realpath "$STATE")" "$f" 2>/dev/null && rm -f "$f"; done
    return 0
}
CLEANUP_HOOK=split_cleanup
marker_of() { grep -lx "rolls_back=$1" $PD/* 2>/dev/null | head -n 1; }
BOOT=$(cat /proc/sys/kernel/random/boot_id)
D=$E/demo
mkdir -p "$D"

# 1. Early, again (skipped), late.
printf 'f1\n' > "$D/f.conf"
printf 's1\n' > "$D/s.conf"
printf 'X=1\n' > "$D/env.conf"
mkdir -p $UD
for x in a b; do printf '[Service]\nEnvironmentFile=%s\nExecStart=/bin/sleep infinity\n' "$D/env.conf" > $UD/$U-$x.service; done
systemctl daemon-reload
hg -- sh -c "printf '[Service]\nType=oneshot\nExecStart=/bin/true\n[Install]\nWantedBy=multi-user.target\n' > $UD/$U.service; systemctl daemon-reload; systemctl enable $U.service 2>/dev/null; echo f2 > $D/f.conf; echo s2 > $D/s.conf; echo X=2 > $D/env.conf" > "$S/s1.out" 2>&1 || { cat "$S/s1.out"; die "1: session failed"; }
TX=$(basename "$(txdir)")
L=/etc/systemd/system/multi-user.target.wants/$U.service
[ -L $L ] || die "1: the session did not enable $U"
rc=0; rb "$TX" --unattended expired --test-crash-at before-units > "$S/rb1.out" 2>&1 || rc=$?
[ $rc = 137 ] || { cat "$S/rb1.out"; die "1: not killed at before-units (exit $rc)"; }
M=$(marker_of "$TX"); RID=$(basename "$M")
grep -qx 'unattended=expired' "$M" || die "1: the marker does not say unattended"
systemctl start $U-a.service
rc=0; "$HG_BIN" recover --boot > "$S/rec1.out" 2>&1 || rc=$?
cat "$S/rec1.out"
[ $rc = 0 ] || die "1: recover --boot exit $rc"
grep -q "early part done" "$S/rec1.out" || die "1: no early part"
[ -e "$M" ] || die "1: the early part removed the marker"
[ "$(cat "$D/f.conf")" = f1 ] || die "1: f.conf not back after the early part"
[ ! -e $UD/$U.service ] || die "1: the unit file is still there"
[ ! -L $L ] || die "1: the enablement link is still there"
grep -qx "boot=$BOOT" "$STATE/tx/$RID/early" && grep -qx 'outcome=done' "$STATE/tx/$RID/early" || { cat "$STATE/tx/$RID/early"; die "1: early mark"; }
grep -qx "boot=$BOOT" "$STATE/tx/$RID/files_done" || die "1: no files_done of this boot"
python3 - "$STATE/tx/$RID/events.jsonl" "$L" <<'EOF' || die "1: the link's removal is not logged"
import json, sys
evs = [json.loads(l) for l in open(sys.argv[1])]
u = [e for e in evs if e.get("op") == "unlink" and e.get("path") == sys.argv[2]]
assert len(u) == 1 and "rb_step" not in u[0], u
assert u[0]["before"]["link"].endswith("/hgt-split.service"), u[0]
EOF
systemctl start $U-b.service
pa=$(systemctl show -p MainPID --value $U-a.service); pb=$(systemctl show -p MainPID --value $U-b.service)
# The same content again, newer times (cloud-init writing it again).
printf 's1\n' > "$D/s.conf"; touch -d '+1 hour' "$D/s.conf"
rc=0; "$HG_BIN" recover --boot > "$S/rec1b.out" 2>&1 || rc=$?
[ $rc = 0 ] && grep -q "early part skipped (the early part already finished in this boot)" "$S/rec1b.out" || { cat "$S/rec1b.out"; die "1: the second early run (exit $rc)"; }
rc=0; "$HG_BIN" recover --late > "$S/rec1c.out" 2>&1 || rc=$?
cat "$S/rec1c.out"
[ $rc = 0 ] || die "1: recover --late exit $rc"
[ ! -e "$M" ] || die "1: the late part left the marker"
python3 -c 'import json,sys; m=json.load(open(sys.argv[1])); assert m["status"]=="finished", m["status"]' "$STATE/tx/$RID/meta.json" || die "1: not finished"
grep -q "s.conf.*rewritten with the same content after the rollback put it back" "$S/rec1c.out" || die "1: the same-content rewrite is not reported"
grep -q "units: restarted $U-a.service (.*it ran with the session's files in this boot)" "$S/rec1c.out" || die "1: $U-a (ran before the early part) not restarted"
! grep -q "restarted $U-b.service" "$S/rec1c.out" || die "1: $U-b (started after the early part) restarted"
[ "$(systemctl show -p MainPID --value $U-b.service)" = "$pb" ] || die "1: $U-b's process changed"
[ "$(systemctl show -p MainPID --value $U-a.service)" != "$pa" ] || die "1: $U-a's process is the same"
systemctl stop $U-a.service $U-b.service
# The rollback of the rollback: the link removed as a file comes back.
rc=0; rb "$RID" > "$S/rbrb.out" 2>&1 || rc=$?
[ $rc = 0 ] || { cat "$S/rbrb.out"; die "1: rollback of the rollback exit $rc"; }
[ -L $L ] && [ -f $UD/$U.service ] && [ "$(cat "$D/f.conf")" = f2 ] || { cat "$S/rbrb.out"; die "1: the rollback of the rollback did not put the link, the unit and f.conf back"; }
systemctl is-enabled --quiet $U.service || die "1: $U not enabled again"
echo "1: early part (files, links as files), skipped again in the same boot, late part finished it (restart only of what ran before; same content done); its rollback put the link back"

# 2. The retry rule.
printf 'g1\n' > "$D/g.conf"
hg -- sh -c "echo g2 > $D/g.conf" > /dev/null 2>&1 || die "2: session failed"
TX2=$(basename "$(txdir)")
rc=0; rb "$TX2" --unattended expired --test-crash-at before-units > /dev/null 2>&1 || rc=$?
[ $rc = 137 ] || die "2: not killed (exit $rc)"
M2=$(marker_of "$TX2"); R2=$(basename "$M2")
printf 'v=1\nboot=other\nstarts=1\noutcome=timeout\nat=x\n' > "$STATE/tx/$R2/early"
rc=0; "$HG_BIN" recover --boot > "$S/rec2.out" 2>&1 || rc=$?
[ $rc = 0 ] && grep -q "early part skipped (the early part timed out at an earlier boot" "$S/rec2.out" || { cat "$S/rec2.out"; die "2: a timed-out attempt ran again (exit $rc)"; }
[ "$(cat "$D/g.conf")" = g2 ] || die "2: the skipped early part changed g.conf"
printf 'v=1\nboot=other\nstarts=1\noutcome=none\nat=x\n' > "$STATE/tx/$R2/early"
rc=0; "$HG_BIN" recover --boot > "$S/rec2b.out" 2>&1 || rc=$?
[ $rc = 0 ] && grep -q "early part done" "$S/rec2b.out" || { cat "$S/rec2b.out"; die "2: an interrupted attempt was not retried (exit $rc)"; }
grep -qx 'starts=2' "$STATE/tx/$R2/early" || die "2: the retry is not counted"
printf 'v=1\nboot=other\nstarts=2\noutcome=none\nat=x\n' > "$STATE/tx/$R2/early"
rm -f "$STATE/tx/$R2/files_done"
rc=0; "$HG_BIN" recover --boot > "$S/rec2c.out" 2>&1 || rc=$?
[ $rc = 0 ] && grep -q "early part skipped (the early part was interrupted at two boots in a row)" "$S/rec2c.out" || { cat "$S/rec2c.out"; die "2: a third early run (exit $rc)"; }
rc=0; "$HG_BIN" recover --late > "$S/rec2d.out" 2>&1 || rc=$?
[ $rc = 0 ] && [ ! -e "$M2" ] && [ "$(cat "$D/g.conf")" = g1 ] || { cat "$S/rec2d.out"; die "2: the late part (exit $rc)"; }
echo "2: timed out: not run early; interrupted: retried once, then left to the late part"

# 3. The early part's time runs out.
for x in a b c d; do printf '%s1\n' $x > "$D/$x.conf"; done
hg -- sh -c "for x in a b c d; do echo \${x}2 > $D/\$x.conf; done" > /dev/null 2>&1 || die "3: session failed"
TX3=$(basename "$(txdir)")
rc=0; rb "$TX3" --unattended expired --test-crash-at before-units > /dev/null 2>&1 || rc=$?
[ $rc = 137 ] || die "3: not killed (exit $rc)"
M3=$(marker_of "$TX3"); R3=$(basename "$M3")
rc=0; "$HG_BIN" recover --boot --test-early-steps=2 > "$S/rec3.out" 2>&1 || rc=$?
cat "$S/rec3.out"
[ $rc = 0 ] && grep -q "the early part's time ran out at step" "$S/rec3.out" || die "3: no timeout (exit $rc)"
grep -qx 'outcome=timeout' "$STATE/tx/$R3/early" || die "3: the outcome is not timeout"
python3 -c 'import json,sys; m=json.load(open(sys.argv[1])); assert m["test"]=={"early_steps":2}, m.get("test")' "$STATE/tx/$R3/meta.json" || die "3: the test option is not recorded"
[ ! -e "$STATE/tx/$R3/files_done" ] || die "3: files_done after a timeout"
left=0; for x in a b c d; do [ "$(cat "$D/$x.conf")" = ${x}2 ] && left=$((left + 1)); done
[ $left -gt 0 ] || die "3: every file went back before the time ran out"
rc=0; "$HG_BIN" recover --boot > "$S/rec3b.out" 2>&1 || rc=$?
grep -q "early part skipped (the early part timed out in this boot)" "$S/rec3b.out" || { cat "$S/rec3b.out"; die "3: run early again after a timeout"; }
rc=0; "$HG_BIN" recover --late > "$S/rec3c.out" 2>&1 || rc=$?
cat "$S/rec3c.out"
[ $rc = 0 ] && [ ! -e "$M3" ] || die "3: the late part (exit $rc)"
for x in a b c d; do [ "$(cat "$D/$x.conf")" = ${x}1 ] || die "3: $x.conf not back"; done
echo "3: the early part's time ran out ($left of 4 left): the late part put back the rest"

# 4. Changed between the parts.
printf 'c1\n' > "$D/c.conf"
hg -- sh -c "echo c2 > $D/c.conf" > /dev/null 2>&1 || die "4: session failed"
TX4=$(basename "$(txdir)")
rc=0; rb "$TX4" --unattended expired --test-crash-at before-units > /dev/null 2>&1 || rc=$?
[ $rc = 137 ] || die "4: not killed (exit $rc)"
M4=$(marker_of "$TX4")
"$HG_BIN" recover --boot > "$S/rec4.out" 2>&1 || { cat "$S/rec4.out"; die "4: recover --boot"; }
[ "$(cat "$D/c.conf")" = c1 ] || die "4: c.conf not back after the early part"
echo c9 > "$D/c.conf"
rc=0; "$HG_BIN" recover --late > "$S/rec4b.out" 2>&1 || rc=$?
cat "$S/rec4b.out"
[ $rc = 4 ] || die "4: recover --late exit $rc, want 4"
[ "$(cat "$D/c.conf")" = c9 ] || die "4: the change after the early part was overwritten"
grep -q "c.conf.*changed after the rollback put it back" "$S/rec4b.out" || die "4: not said"
[ ! -e "$M4" ] || die "4: marker left"
echo "4: changed between the parts: left, reported, exit 4"
