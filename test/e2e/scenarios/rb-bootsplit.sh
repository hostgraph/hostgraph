# The boot split without a reboot (phase 3 step 5, R1-R5; docs/rollback.md
# -> The boot split). Each session's meta.json names another boot (as a
# rollback at boot sees it); an unattended rollback (D17) interrupted
# before its first action (before-units), as a crash leaves it. The
# reboot is never requested (`recover --test-no-reboot`); `next_boot`
# stands for it (the marks name an earlier boot).
# 1. `recover --boot`, the early part: the files go back; a unit the
#    session enabled (PID 1's links) whose file the rollback removes loses
#    its link as a file (logged, no rb_step); no call to systemd. A file
#    changed in this boot, everything back: it wants the one reboot
#    (marks `stepped` and `rebooted` of this boot, meta.json `reboot`),
#    the marker stays. After the reboot: a file rewritten with its original
#    content is done (times left); nothing changed in that boot, so the late
#    part finishes the rollback without a reboot (no unit call). The rollback
#    of the rollback puts the link and the unit back.
# 2. The retry rule: an attempt that timed out at another boot is not run
#    early; one without an outcome is retried once, then skipped. A late
#    part run again in the boot of its reboot request asks again.
# 3. The early part's time runs out (`--test-early-steps`): outcome
#    timeout, no files_done; the late part puts back the rest and wants
#    the reboot.
# 4. A file the early part put back changes before the boot after the
#    reboot: a conflict like any other (D17: left, reported), exit 4, no
#    second reboot.
# 5. The early part hangs (`--test-early-hang 2`); a SIGTERM sooner than
#    the unit's start timeout leaves the attempt without an outcome; the
#    late part does the rest.
# 6. `--test-early-slow MS`: each early step waits MS (adopted at boot).
# 7. R5: a file not back (a conflict skipped): no reboot; a person is
#    needed (`needs_person` reason=reboot, `list` shows it in this boot
#    only), the marker stays; after a reboot the boot parts finish it.
# 8. rollback.sh --pending --at-boot (no binary): links as files, exit 6
#    (its `rebooted` mark, by=rollback.sh); after the reboot it finishes.
# 9. A person's rollback in another boot: no reboot, the report says that
#    a reboot completes it.
source "$E2E/lib.sh"
setup rb-bootsplit
[ -d /run/systemd/system ] || skip "PID 1 is not systemd"
PD=/var/lib/hostgraph/pending
U=hgt-split
UD=/usr/local/lib/systemd/system
made_ud=
[ -d $UD ] || made_ud=1
split_cleanup() {
    systemctl disable $U.service $U-b.service > /dev/null 2>&1 || true
    rm -f $UD/$U.service $UD/$U-b.service /etc/systemd/system/multi-user.target.wants/$U.service /etc/systemd/system/multi-user.target.wants/$U-b.service
    [ -z "$made_ud" ] || rmdir $UD 2> /dev/null || true
    systemctl daemon-reload || true
    for f in $PD/*; do grep -qx "state_dir=$(realpath "$STATE")" "$f" 2>/dev/null && rm -f "$f"; done
    return 0
}
CLEANUP_HOOK=split_cleanup
marker_of() { grep -lx "rolls_back=$1" $PD/* 2>/dev/null | head -n 1; }
BOOT=$(cat /proc/sys/kernel/random/boot_id)
FAKE=00000000-0000-4000-8000-0000000000aa
PREV=00000000-0000-4000-8000-0000000000bb
D=$E/demo
mkdir -p "$D"
# The session ran in another boot.
fake_boot() {
    python3 - "$STATE/tx/$1/meta.json" "$FAKE" <<'EOF'
import json, sys
p = sys.argv[1]; m = json.load(open(p)); m["host"]["boot_id"] = sys.argv[2]
open(p, "w").write(json.dumps(m))
EOF
}
# The machine rebooted: the marks of this boot name an earlier one.
next_boot() {
    local f
    for f in early files_done stepped rebooted; do
        [ -f "$STATE/tx/$1/$f" ] && sed -i "s/^boot=$BOOT\$/boot=$PREV/" "$STATE/tx/$1/$f"
    done
    return 0
}
mark_is() { grep -qx "boot=$BOOT" "$STATE/tx/$1/$2" 2>/dev/null; }
meta_reboot() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("reboot",{}).get("state",""))' "$STATE/tx/$1/meta.json"; }
status_of() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["status"])' "$STATE/tx/$1/meta.json"; }
REC() { "$HG_BIN" recover --test-no-reboot "$@"; }
# session N CMD [ROLLBACK OPTION...]: a session in another boot, its
# unattended rollback killed before its first action. Sets TX, M, RID.
session() {
    hg -- sh -c "$2" > "$S/s$1.out" 2>&1 || { cat "$S/s$1.out"; die "$1: session failed"; }
    TX=$(basename "$(txdir)")
    fake_boot "$TX"
    shift 2
    local rc=0
    rb "$TX" --unattended expired "$@" --test-crash-at before-units > "$S/rbk.out" 2>&1 || rc=$?
    [ $rc = 137 ] || { cat "$S/rbk.out"; die "not killed at before-units (exit $rc)"; }
    M=$(marker_of "$TX"); RID=$(basename "$M")
}

# 1. Early: files and a link as a file, the reboot wanted; after it, done.
printf 'f1\n' > "$D/f.conf"
printf 's1\n' > "$D/s.conf"
mkdir -p $UD
session 1 "printf '[Service]\nType=oneshot\nExecStart=/bin/true\n[Install]\nWantedBy=multi-user.target\n' > $UD/$U.service; systemctl daemon-reload; systemctl enable $U.service 2>/dev/null; echo f2 > $D/f.conf; echo s2 > $D/s.conf"
L=/etc/systemd/system/multi-user.target.wants/$U.service
[ -L $L ] || die "1: the session did not enable $U"
grep -qx 'unattended=expired' "$M" || die "1: the marker does not say unattended"
rc=0; REC --boot > "$S/rec1.out" 2>&1 || rc=$?
cat "$S/rec1.out"
[ $rc = 0 ] || die "1: recover --boot exit $rc"
grep -q "early part done: .*the machine reboots once" "$S/rec1.out" || die "1: the early part does not want the reboot"
grep -q "test: the reboot is not requested" "$S/rec1.out" || die "1: no reboot decision"
! grep '^units: ' "$S/rec1.out" | grep -v ' as files ' | grep -q '^units: \(stopped\|started\|restarted\|enabled\|disabled\|daemon-reload\)' || die "1: a unit call in the early part"
[ -e "$M" ] || die "1: the early part removed the marker"
[ "$(cat "$D/f.conf")" = f1 ] || die "1: f.conf not back after the early part"
[ ! -e $UD/$U.service ] || die "1: the unit file is still there"
[ ! -L $L ] || die "1: the enablement link is still there"
grep -q "units: disabled $U.service as files (.*): 1 link removed, 0 made; the next boot applies them" "$S/rec1.out" || die "1: the link's removal is not reported"
grep -qx 'outcome=done' "$STATE/tx/$RID/early" && mark_is "$RID" early || { cat "$STATE/tx/$RID/early"; die "1: early mark"; }
mark_is "$RID" files_done && mark_is "$RID" stepped && mark_is "$RID" rebooted || die "1: files_done, stepped, rebooted of this boot"
[ "$(meta_reboot "$RID")" = wanted ] || die "1: meta.json reboot is not 'wanted'"
python3 - "$STATE/tx/$RID/events.jsonl" "$L" <<'EOF' || die "1: the link's removal is not logged"
import json, sys
evs = [json.loads(l) for l in open(sys.argv[1])]
u = [e for e in evs if e.get("op") == "unlink" and e.get("path") == sys.argv[2]]
assert len(u) == 1 and "rb_step" not in u[0], u
assert u[0]["before"]["link"].endswith("/hgt-split.service"), u[0]
assert not [e for e in evs if e.get("op") == "command"], "a command in the early part"
EOF
# The boot after the reboot. The same content again, newer times (cloud-init).
next_boot "$RID"
printf 's1\n' > "$D/s.conf"; touch -d '+1 hour' "$D/s.conf"
n1=$(wc -l < "$STATE/tx/$RID/events.jsonl")
rc=0; REC --boot > "$S/rec1b.out" 2>&1 || rc=$?
cat "$S/rec1b.out"
[ $rc = 0 ] && grep -q "early part done: .*nothing changed in this boot" "$S/rec1b.out" || { tail -n +$((n1 + 1)) "$STATE/tx/$RID/events.jsonl" | cut -c1-300; die "1: the early part after the reboot (exit $rc)"; }
! mark_is "$RID" stepped || die "1: a change after the reboot"
rc=0; REC --late > "$S/rec1c.out" 2>&1 || rc=$?
cat "$S/rec1c.out"
[ $rc = 0 ] || die "1: recover --late exit $rc"
[ ! -e "$M" ] || die "1: the late part left the marker"
[ "$(status_of "$RID")" = finished ] || die "1: not finished"
grep -q "s.conf.*rewritten with the same content after the rollback put it back" "$S/rec1c.out" "$S/rec1b.out" || die "1: the same-content rewrite is not reported"
! grep -q '^units: \(stopped\|started\|restarted\|enabled\|disabled\|daemon-reload\)' "$S/rec1c.out" || die "1: a unit call in the late part"
! grep -q 'test: the reboot is not requested' "$S/rec1c.out" || die "1: a second reboot"
# The rollback of the rollback: the link removed as a file comes back.
rc=0; rb "$RID" > "$S/rbrb.out" 2>&1 || rc=$?
[ $rc = 0 ] || { cat "$S/rbrb.out"; die "1: rollback of the rollback exit $rc"; }
[ -L $L ] && [ -f $UD/$U.service ] && [ "$(cat "$D/f.conf")" = f2 ] || { cat "$S/rbrb.out"; die "1: the rollback of the rollback did not put the link, the unit and f.conf back"; }
systemctl is-enabled --quiet $U.service || die "1: $U not enabled again"
echo "1: early part (files, a link as a file, no call to systemd) wanted the one reboot; after it, the late part finished without one (same content done); its rollback put the link back"

# 2. The retry rule; the late part asks again in the boot of its request.
printf 'g1\n' > "$D/g.conf"
session 2 "echo g2 > $D/g.conf"
printf 'v=1\nboot=other\nstarts=1\noutcome=timeout\nat=x\n' > "$STATE/tx/$RID/early"
rc=0; REC --boot > "$S/rec2.out" 2>&1 || rc=$?
[ $rc = 0 ] && grep -q "early part skipped (the early part timed out at an earlier boot" "$S/rec2.out" || { cat "$S/rec2.out"; die "2: a timed-out attempt ran again (exit $rc)"; }
[ "$(cat "$D/g.conf")" = g2 ] || die "2: the skipped early part changed g.conf"
printf 'v=1\nboot=other\nstarts=1\noutcome=none\nat=x\n' > "$STATE/tx/$RID/early"
rc=0; REC --boot > "$S/rec2b.out" 2>&1 || rc=$?
[ $rc = 0 ] && grep -q "early part done" "$S/rec2b.out" || { cat "$S/rec2b.out"; die "2: an interrupted attempt was not retried (exit $rc)"; }
grep -qx 'starts=2' "$STATE/tx/$RID/early" || die "2: the retry is not counted"
printf 'v=1\nboot=other\nstarts=2\noutcome=none\nat=x\n' > "$STATE/tx/$RID/early"
rm -f "$STATE/tx/$RID/files_done"
rc=0; REC --boot > "$S/rec2c.out" 2>&1 || rc=$?
[ $rc = 0 ] && grep -q "early part skipped (the early part was interrupted at two boots in a row)" "$S/rec2c.out" || { cat "$S/rec2c.out"; die "2: a third early run (exit $rc)"; }
rc=0; REC --late > "$S/rec2d.out" 2>&1 || rc=$?
[ $rc = 0 ] && [ -e "$M" ] && grep -q "test: the reboot is not requested" "$S/rec2d.out" || { cat "$S/rec2d.out"; die "2: the late part in the boot of the request (exit $rc)"; }
next_boot "$RID"
rc=0; REC --late > "$S/rec2e.out" 2>&1 || rc=$?
[ $rc = 0 ] && [ ! -e "$M" ] && [ "$(cat "$D/g.conf")" = g1 ] || { cat "$S/rec2e.out"; die "2: the late part after the reboot (exit $rc)"; }
echo "2: timed out: not run early; interrupted: retried once, then skipped; the late part asked again in the boot of the request"

# 3. The early part's time runs out.
for x in a b c d; do printf '%s1\n' $x > "$D/$x.conf"; done
session 3 "for x in a b c d; do echo \${x}2 > $D/\$x.conf; done"
rc=0; REC --boot --test-early-steps=2 > "$S/rec3.out" 2>&1 || rc=$?
cat "$S/rec3.out"
[ $rc = 0 ] && grep -q "the early part's time ran out at step" "$S/rec3.out" || die "3: no timeout (exit $rc)"
! grep -q "test: the reboot is not requested" "$S/rec3.out" || die "3: a reboot with the file plan unfinished"
grep -qx 'outcome=timeout' "$STATE/tx/$RID/early" || die "3: the outcome is not timeout"
python3 -c 'import json,sys; m=json.load(open(sys.argv[1])); assert m["test"]=={"early_steps":2}, m.get("test")' "$STATE/tx/$RID/meta.json" || die "3: the test option is not recorded"
[ ! -e "$STATE/tx/$RID/files_done" ] || die "3: files_done after a timeout"
left=0; for x in a b c d; do [ "$(cat "$D/$x.conf")" = ${x}2 ] && left=$((left + 1)); done
[ $left -gt 0 ] || die "3: every file went back before the time ran out"
rc=0; REC --boot > "$S/rec3b.out" 2>&1 || rc=$?
grep -q "early part skipped (the early part timed out in this boot)" "$S/rec3b.out" || { cat "$S/rec3b.out"; die "3: run early again after a timeout"; }
rc=0; REC --late > "$S/rec3c.out" 2>&1 || rc=$?
cat "$S/rec3c.out"
[ $rc = 0 ] && grep -q "test: the reboot is not requested" "$S/rec3c.out" && mark_is "$RID" rebooted || die "3: the late part did not want the reboot (exit $rc)"
for x in a b c d; do [ "$(cat "$D/$x.conf")" = ${x}1 ] || die "3: $x.conf not back"; done
next_boot "$RID"
rc=0; REC --late > "$S/rec3d.out" 2>&1 || rc=$?
[ $rc = 0 ] && [ ! -e "$M" ] || { cat "$S/rec3d.out"; die "3: after the reboot (exit $rc)"; }
echo "3: the early part's time ran out ($left of 4 left): the late part put back the rest, then the one reboot"

# 4. Changed before the boot after the reboot: a conflict, no second reboot.
printf 'c1\n' > "$D/c.conf"
session 4 "echo c2 > $D/c.conf"
REC --boot > "$S/rec4.out" 2>&1 || { cat "$S/rec4.out"; die "4: recover --boot"; }
[ "$(cat "$D/c.conf")" = c1 ] && mark_is "$RID" rebooted || die "4: c.conf not back, or no reboot wanted"
next_boot "$RID"
echo c9 > "$D/c.conf"
REC --boot > "$S/rec4b.out" 2>&1 || { cat "$S/rec4b.out"; die "4: recover --boot after the reboot"; }
rc=0; REC --late > "$S/rec4c.out" 2>&1 || rc=$?
cat "$S/rec4c.out"
[ $rc = 4 ] || die "4: recover --late exit $rc, want 4"
[ "$(cat "$D/c.conf")" = c9 ] || die "4: the change after the reboot was overwritten"
grep -q "c.conf" "$S/rec4c.out" "$S/rec4b.out" || die "4: the conflict is not reported"
! grep -q "test: the reboot is not requested" "$S/rec4b.out" "$S/rec4c.out" || die "4: a second reboot"
[ ! -e "$M" ] || die "4: marker left"
echo "4: changed before the boot after the reboot: left, reported, exit 4, no second reboot"

# 5. The early part hangs; a SIGTERM before the start timeout.
for x in h1 h2 h3; do printf '%s-1\n' $x > "$D/$x.conf"; done
session 5 "for x in h1 h2 h3; do echo \$x-2 > $D/\$x.conf; done" --test-early-hang 2
python3 -c 'import json,sys; m=json.load(open(sys.argv[1])); assert m["test"]=={"early_hang":2}, m.get("test")' "$STATE/tx/$RID/meta.json" || die "5: the test option is not recorded"
"$HG_BIN" recover --test-no-reboot --boot > "$S/rec5.out" 2>&1 &
rp=$!
for i in $(seq 100); do grep -q "hangs at plan step 2" "$S/rec5.out" && break; sleep 0.1; done
grep -q "hangs at plan step 2" "$S/rec5.out" || { kill -9 $rp; cat "$S/rec5.out"; die "5: the early part did not hang"; }
kill -TERM $rp
rc=0; wait $rp || rc=$?
[ $rc = 143 ] || { cat "$S/rec5.out"; die "5: exit $rc after SIGTERM, want 143"; }
grep -q "SIGTERM, the early unit's start timeout" "$S/rec5.out" && die "5: a SIGTERM after 1 s taken for the start timeout"
grep -qx 'outcome=none' "$STATE/tx/$RID/early" && grep -qx 'starts=1' "$STATE/tx/$RID/early" || { cat "$STATE/tx/$RID/early"; die "5: the attempt mark is not 'none', starts 1"; }
[ -e "$M" ] || die "5: marker gone"
rc=0; REC --late > "$S/rec5b.out" 2>&1 || rc=$?
[ $rc = 0 ] && grep -q "test: the reboot is not requested" "$S/rec5b.out" || { cat "$S/rec5b.out"; die "5: the late part (exit $rc)"; }
for x in h1 h2 h3; do [ "$(cat "$D/$x.conf")" = $x-1 ] || die "5: $x.conf not back"; done
next_boot "$RID"
REC --late > "$S/rec5c.out" 2>&1 && [ ! -e "$M" ] || { cat "$S/rec5c.out"; die "5: after the reboot"; }
echo "5: the early part hung, SIGTERM before the start timeout: outcome none; the late part finished the files, then the one reboot"

# 6. Slow early steps.
for x in w1 w2 w3; do printf '%s-1\n' $x > "$D/$x.conf"; done
session 6 "for x in w1 w2 w3; do echo \$x-2 > $D/\$x.conf; done" --test-early-slow 500
t0=$(date +%s%N)
REC --boot > "$S/rec6.out" 2>&1 || { cat "$S/rec6.out"; die "6: recover --boot"; }
ms=$(( ($(date +%s%N) - t0) / 1000000 ))
[ $ms -ge 1500 ] || { cat "$S/rec6.out"; die "6: the early part took ${ms} ms, want >= 1500 (3 steps of 500 ms)"; }
next_boot "$RID"
REC --late > "$S/rec6b.out" 2>&1 && [ ! -e "$M" ] || { cat "$S/rec6b.out"; die "6: recover --late"; }
echo "6: slow early steps (${ms} ms for 3)"

# 7. R5: not every file back: no reboot, a person is needed.
printf 'k1\n' > "$D/k.conf"; printf 'j1\n' > "$D/j.conf"
session 7 "echo k2 > $D/k.conf; echo j2 > $D/j.conf"
echo j9 > "$D/j.conf"
REC --boot > "$S/rec7.out" 2>&1 || { cat "$S/rec7.out"; die "7: recover --boot"; }
cat "$S/rec7.out"
[ "$(cat "$D/k.conf")" = k1 ] && [ "$(cat "$D/j.conf")" = j9 ] || die "7: k.conf not back, or j.conf overwritten"
! grep -q "test: the reboot is not requested" "$S/rec7.out" || die "7: the early part rebooted with a file not back"
rc=0; REC --late > "$S/rec7b.out" 2>&1 || rc=$?
cat "$S/rec7b.out"
! grep -q "test: the reboot is not requested" "$S/rec7b.out" || die "7: rebooted with a file not back"
grep -q "boot: this boot started before the rollback had put the files back, and it did not reboot: 1 file step skipped" "$S/rec7b.out" || die "7: the report does not say why there is no reboot"
grep -qx 'reason=reboot' "$STATE/tx/$RID/needs_person" && grep -qx "boot=$BOOT" "$STATE/tx/$RID/needs_person" || die "7: no needs_person for the reboot"
[ -e "$M" ] || die "7: the marker went: the boot after a reboot would not finish it"
[ "$(meta_reboot "$RID")" = not_made ] && [ "$(status_of "$RID")" = interrupted ] || die "7: meta.json reboot/status"
"$HG_BIN" list --state-dir "$STATE" --json | python3 -c '
import json, sys
r = [t for t in json.load(sys.stdin) if t["txid"] == sys.argv[1]]
assert r and r[0]["status"] == "needs_person", r' "$RID" || die "7: list does not show needs_person"
next_boot "$RID"; sed -i "s/^boot=$BOOT\$/boot=$PREV/" "$STATE/tx/$RID/needs_person"
"$HG_BIN" list --state-dir "$STATE" --json | python3 -c '
import json, sys
r = [t for t in json.load(sys.stdin) if t["txid"] == sys.argv[1]]
assert r and r[0]["status"] != "needs_person", r' "$RID" || die "7: list shows needs_person after the reboot"
REC --boot > "$S/rec7c.out" 2>&1 || { cat "$S/rec7c.out"; die "7: recover --boot after the reboot"; }
rc=0; REC --late > "$S/rec7d.out" 2>&1 || rc=$?
[ $rc = 4 ] && [ ! -e "$M" ] && [ "$(status_of "$RID")" = incomplete ] || { cat "$S/rec7d.out"; die "7: after the reboot (exit $rc, want 4)"; }
echo "7: a file not back: no reboot, needs_person in this boot (marker kept); after a reboot the boot parts finished it (exit 4)"

# 8. rollback.sh at boot (no binary): links as files, exit 6, then done.
printf 'v1\n' > "$D/v.conf"
session 8 "printf '[Service]\nType=oneshot\nExecStart=/bin/true\n[Install]\nWantedBy=multi-user.target\n' > $UD/$U-b.service; systemctl daemon-reload; systemctl enable $U-b.service 2>/dev/null; echo v2 > $D/v.conf"
LB=/etc/systemd/system/multi-user.target.wants/$U-b.service
[ -L $LB ] || die "8: the session did not enable $U-b"
rb "$TX" --script > /dev/null 2>&1 || die "8: rollback --script"
SH=$(sed -n 's/^rollback_sh=//p' "$M")
rc=0; sh "$SH" --pending "$M" --at-boot > "$S/sh8.out" 2>&1 || rc=$?
cat "$S/sh8.out"
[ $rc = 6 ] || die "8: rollback.sh --at-boot exit $rc, want 6"
[ "$(cat "$D/v.conf")" = v1 ] && [ ! -L $LB ] && [ ! -e $UD/$U-b.service ] || die "8: files or the link not back"
grep -qx 'by=rollback.sh' "$STATE/tx/$RID/rebooted" && mark_is "$RID" rebooted && mark_is "$RID" stepped || die "8: rollback.sh's marks"
grep -q "units: disabled $U-b.service as files (" "$S/sh8.out" || die "8: the link as a file is not reported"
! grep '^units: ' "$S/sh8.out" | grep -v ' as files ' | grep -q '^units: \(stopped\|started\|restarted\|enabled\|disabled\|daemon-reload\)' || die "8: a unit call at boot"
[ -e "$M" ] || die "8: the marker went before the reboot"
next_boot "$RID"
rc=0; sh "$SH" --pending "$M" --at-boot > "$S/sh8b.out" 2>&1 || rc=$?
[ $rc = 0 ] && [ ! -e "$M" ] && [ -f "$STATE/tx/$RID/completed" ] || { cat "$S/sh8b.out"; die "8: after the reboot (exit $rc)"; }
echo "8: rollback.sh --at-boot: files and the link as a file, exit 6 (rebooted by=rollback.sh); after the reboot it finished"

# 9. A person's rollback in another boot: no reboot; a reboot completes it
# (a file the boot reads: a sysctl.d file, a comment only).
SC=/etc/sysctl.d/99-hgt-bootsplit.conf
rm -f $SC
hg -- sh -c "printf '# hostgraph e2e\\n' > $SC" > /dev/null 2>&1 || die "9: session failed"
TX9=$(basename "$(txdir)")
fake_boot "$TX9"
rc=0; rb "$TX9" > "$S/rb9.out" 2>&1 || rc=$?
cat "$S/rb9.out"
[ $rc = 0 ] && [ ! -e $SC ] || die "9: the rollback (exit $rc)"
grep -q "boot: the host rebooted since the session, and this boot started from the session's files: what the boot set up from them may still be the session's (kernel parameters); a reboot completes the rollback" "$S/rb9.out" || die "9: the report does not say a reboot completes it"
echo "9: a person's rollback in another boot: no reboot, the report says a reboot completes it"

# 10. `.second`: an access file (a test sshd config, --test-sshd-config)
# changed again in the boot after the one reboot: forced back (D17), no
# second reboot; the rollback ends with exceptions (exit 4), the marker
# removed (no stop repeated at every boot), needs_person reason=reboot.
CF=$E/sshd_config
printf 'Port 2222\n' > "$CF"
session 10 "echo 'Banner none' >> $CF" --test-sshd-config "$CF"
REC --boot > "$S/rec10.out" 2>&1 || { cat "$S/rec10.out"; die "10: recover --boot"; }
[ "$(cat "$CF")" = "Port 2222" ] && mark_is "$RID" rebooted || { cat "$S/rec10.out"; die "10: the config not back, or no reboot wanted"; }
next_boot "$RID"
echo 'Banner again' >> "$CF"
REC --boot > "$S/rec10b.out" 2>&1 || { cat "$S/rec10b.out"; die "10: recover --boot after the reboot"; }
rc=0; REC --late > "$S/rec10c.out" 2>&1 || rc=$?
cat "$S/rec10b.out" "$S/rec10c.out"
[ $rc = 4 ] || die "10: recover --late exit $rc, want 4"
[ "$(cat "$CF")" = "Port 2222" ] || die "10: the access file was not forced back"
grep -q "boot: a file changed again in this boot, after the rollback's one reboot" "$S/rec10c.out" || die "10: no '.second' line"
! grep -q "test: the reboot is not requested" "$S/rec10b.out" "$S/rec10c.out" || die "10: a second reboot"
[ ! -e "$M" ] || die "10: the marker is left (the next boot would force it again)"
grep -qx 'reason=reboot' "$STATE/tx/$RID/needs_person" || die "10: no needs_person"
[ "$(status_of "$RID")" = incomplete ] || die "10: status $(status_of "$RID"), want incomplete"
echo "10: an access file changed again after the one reboot: forced, no second reboot, ended with exceptions (exit 4), a person is needed"
