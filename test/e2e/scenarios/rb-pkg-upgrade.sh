# Package rollback: an upgrade 1.0 -> 2.0 with the conffile edited in the
# session and big.bin (2 MiB) over --max-copy-size: its original is not
# saved, so session end keeps the 1.0 .deb from apt's archive cache and
# rollback reinstalls it after the files (binary and rollback.sh). The
# binary runs the reinstall supervised, as a transaction of its own that
# belongs to the rollback (`trace --part-of`); a rollback of the rollback
# rolls that part back first, then its own steps: the session's end.
source "$E2E/lib.sh"
setup rb-pkg-upgrade
pkg_setup
dpkg -i "$PKGS/hostgraph-testpkg_1.0_all.deb" > /dev/null
systemctl stop hostgraph-testpkg.service
pkgstate > "$S/before"

for how in binary sh; do
    cp "$PKGS/hostgraph-testpkg_1.0_all.deb" /var/cache/apt/archives/
    # The service starts and stops many times here: systemd's start limit
    # (5 in 10 s) would fail it.
    systemctl reset-failed hostgraph-testpkg.service > /dev/null 2>&1 || true
    # The session stops the service after the upgrade: inactive before and
    # after it, so only the 1.0 reinstall's postinst starts it.
    hg --max-copy-size 1048576 -- bash -c "echo '# local' >> /etc/hostgraph-testpkg/testpkg.conf; dpkg -i --force-confold $PKGS/hostgraph-testpkg_2.0_all.deb && systemctl stop hostgraph-testpkg.service" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "upgrade failed"; }
    rm -f /var/cache/apt/archives/hostgraph-testpkg_1.0_all.deb
    TX=$(basename "$(txdir)")
    [ "$(dpkg-query -W -f '${Version}' hostgraph-testpkg)" = 2.0 ] || die "not upgraded"
    pycheck <<'PY'
import hashlib, os
pk = tx.meta['packages']
assert pk['changes'] == [{'kind': 'upgraded', 'name': 'hostgraph-testpkg', 'arch': 'all', 'from': '1.0',
                          'from_state': 'installed', 'to': '2.0', 'to_state': 'installed'}], pk
[d] = pk['debs']
assert d['path'] == '/usr/share/hostgraph-testpkg/big.bin' and d['source'] == 'archives' and d['error'] is None, d
assert d['deb'] == 'debs/hostgraph-testpkg_1.0_all.deb', d
data = open(os.path.join(tx.dir, d['deb']), 'rb').read()
assert hashlib.sha256(data).hexdigest() == d['sha256']
assert tx.one(op='uncaptured', path='/usr/share/hostgraph-testpkg/big.bin')
PY
    rc=0
    if [ $how = binary ]; then
        # --json: one JSON document, the packages in it.
        rb "$TX" --json > "$S/rb.out" 2> "$S/rb.err" || rc=$?
        [ $rc = 0 ] || { cat "$S/rb.out" "$S/rb.err"; die "binary: rollback exit $rc"; }
        python3 - "$S/rb.out" <<'PY' || { cat "$S/rb.out"; die "binary: --json output"; }
import json, sys
r = json.load(open(sys.argv[1]))
[q] = r['packages']['reinstall']
assert q['outcome'] == 'reinstalled' and q['path'] == '/usr/share/hostgraph-testpkg/big.bin', q
assert q['part'] and q['part'] > r['rollback_txid'], q  # the supervised reinstall's transaction
assert r['packages']['dpkg_query'] == 'as before' and r['exit'] == 0, r['packages']
acts = [(x['action'], x['unit'], x['reason'], x['outcome']) for x in r['units']['actions']]
assert ('stop', 'hostgraph-testpkg.service', 'started by the reinstall, inactive before the session', 'done') in acts, acts
PY
    else
        sh "$(txdir)/rollback.sh" > "$S/rb.out" 2>&1 || rc=$?
        [ $rc = 0 ] || { cat "$S/rb.out"; die "sh: rollback exit $rc"; }
        grep -q '^packages: hostgraph-testpkg 1.0 reinstalled from .*/debs/hostgraph-testpkg_1.0_all.deb (/usr/share/hostgraph-testpkg/big.bin was not saved)$' "$S/rb.out" ||
            { cat "$S/rb.out"; die "sh: no reinstall line"; }
    fi
    # Started by the 1.0 reinstall's postinst: stopped.
    ! systemctl is-active --quiet hostgraph-testpkg.service || { cat "$S/rb.out"; die "$how: the service still runs after the rollback"; }
    if [ $how = sh ]; then
        grep -qx 'units: stopped hostgraph-testpkg.service (started by the reinstall, inactive before the session)' "$S/rb.out" || { cat "$S/rb.out"; die "sh: no stop line"; }
    fi
    pkgstate > "$S/after"
    diff "$S/before" "$S/after" || { cat "$S/rb.out"; die "$how: package state differs after the rollback"; }
    grep -qx 'setting = 1' /etc/hostgraph-testpkg/testpkg.conf || die "$how: conffile not back"
done

# At boot (another boot, faked: the session's boot id in meta.json): the
# rollback crashes after its last step (killed at a failpoint); `recover
# --boot`, the early part, does no reinstall (maintainer scripts expect a
# running system) and does not reboot (the late part reinstalls first);
# `recover --late` reinstalls, then wants the one reboot
# (`--test-crash-at no-reboot`: not requested); after it (the marks moved to an
# earlier boot) the late part finishes. No unit step at boot: the
# service the session's package started is the reboot's to stop
# (stopped here by hand: the reboot is not real).
cp "$PKGS/hostgraph-testpkg_1.0_all.deb" /var/cache/apt/archives/
systemctl reset-failed hostgraph-testpkg.service > /dev/null 2>&1 || true
hg --max-copy-size 1048576 -- dpkg -i --force-confold "$PKGS/hostgraph-testpkg_2.0_all.deb" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "upgrade failed"; }
rm -f /var/cache/apt/archives/hostgraph-testpkg_1.0_all.deb
TX=$(basename "$(txdir)")
python3 - "$STATE/tx/$TX/meta.json" <<'PY'
import json, sys
p = sys.argv[1]; m = json.load(open(p))
m['host']['boot_id'] = '00000000-0000-0000-0000-0000000000aa'
json.dump(m, open(p, 'w'))
PY
rc=0
rb "$TX" --test-crash-at after-end-times > "$S/rb.out" 2>&1 || rc=$?
[ $rc = 137 ] || { cat "$S/rb.out"; die "boot: rollback exit $rc, want the kill (137)"; }
RID=$(basename "$(grep -lx "rolls_back=$TX" /var/lib/hostgraph/pending/* | head -n 1)")
"$HG_BIN" recover --boot --test-crash-at no-reboot > "$S/recover.out" 2>&1 || true
grep -q "early part done: .*packages are reinstalled in the late part" "$S/recover.out" || { cat "$S/recover.out"; die "boot: the early part did not leave the reinstall to the late part"; }
grep -q "test: the reboot is not requested" "$S/recover.out" && { cat "$S/recover.out"; die "boot: the early part rebooted before the reinstall"; }
dpkg --verify hostgraph-testpkg | grep -q '/usr/share/hostgraph-testpkg/big.bin$' || die "boot: big.bin should still differ after the early part"
rc=0
"$HG_BIN" recover --late --test-crash-at no-reboot > "$S/rb.out" 2>&1 || rc=$?
[ $rc = 0 ] || { cat "$S/rb.out"; die "boot: recover --late exit $rc"; }
grep -q '^packages: hostgraph-testpkg 1.0 reinstalled from ' "$S/rb.out" || { cat "$S/rb.out"; die "boot: no reinstall in the late part"; }
grep -q "test: the reboot is not requested" "$S/rb.out" || { cat "$S/rb.out"; die "boot: no reboot after the reinstall"; }
B=$(cat /proc/sys/kernel/random/boot_id)
for f in early files_done stepped rebooted; do
    [ -f "$STATE/tx/$RID/$f" ] && sed -i "s/$B/00000000-0000-4000-8000-0000000000bb/g" "$STATE/tx/$RID/$f"
done
n1=$(wc -l < "$STATE/tx/$RID/events.jsonl")
rc=0
"$HG_BIN" recover --late --test-crash-at no-reboot > "$S/rb2.out" 2>&1 || rc=$?
[ $rc = 0 ] && [ ! -e "/var/lib/hostgraph/pending/$RID" ] || { cat "$S/rb2.out"; tail -n +$((n1 + 1)) "$STATE/tx/$RID/events.jsonl" | grep -v '"op":"\(final\|rb_done\)"' | cut -c1-260; die "boot: after the reboot (exit $rc)"; }
grep -q '^packages: hostgraph-testpkg 1.0 reinstalled' "$S/rb2.out" && { cat "$S/rb2.out"; die "boot: reinstalled again after the reboot"; }
systemctl stop hostgraph-testpkg.service > /dev/null 2>&1 || true
systemctl daemon-reload
pkgstate > "$S/after"
diff "$S/before" "$S/after" || die "boot: package state differs"

# The same at boot without the binary: rollback.sh --pending --at-boot
# puts the files back, reinstalls, wants the reboot (exit 6, marks
# `reinstalled` and `rebooted` by rollback.sh); after it, its rerun makes
# no file pass (it would not know what the reinstall changed): the dpkg
# checks and the report, which says so, then it finishes (exit 0).
cp "$PKGS/hostgraph-testpkg_1.0_all.deb" /var/cache/apt/archives/
systemctl reset-failed hostgraph-testpkg.service > /dev/null 2>&1 || true
hg --max-copy-size 1048576 -- dpkg -i --force-confold "$PKGS/hostgraph-testpkg_2.0_all.deb" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "sh boot: upgrade failed"; }
rm -f /var/cache/apt/archives/hostgraph-testpkg_1.0_all.deb
TX=$(basename "$(txdir)")
python3 - "$STATE/tx/$TX/meta.json" <<'PY'
import json, sys
p = sys.argv[1]; m = json.load(open(p))
m['host']['boot_id'] = '00000000-0000-0000-0000-0000000000aa'
json.dump(m, open(p, 'w'))
PY
rc=0
rb "$TX" --unattended expired --test-crash-at before-units > "$S/rb.out" 2>&1 || rc=$?
[ $rc = 137 ] || { cat "$S/rb.out"; die "sh boot: rollback exit $rc, want the kill (137)"; }
rb "$TX" --script > /dev/null 2>&1 || die "sh boot: rollback --script"
M=$(grep -lx "rolls_back=$TX" /var/lib/hostgraph/pending/* | head -n 1)
RID=$(basename "$M")
SH=$(sed -n 's/^rollback_sh=//p' "$M")
rc=0
sh "$SH" --pending "$M" --at-boot > "$S/sh.out" 2>&1 || rc=$?
[ $rc = 6 ] || { cat "$S/sh.out"; die "sh boot: rollback.sh exit $rc, want 6"; }
grep -q '^packages: hostgraph-testpkg 1.0 reinstalled from ' "$S/sh.out" || { cat "$S/sh.out"; die "sh boot: no reinstall"; }
grep -qx 'by=rollback.sh' "$STATE/tx/$RID/reinstalled" && grep -qx 'by=rollback.sh' "$STATE/tx/$RID/rebooted" || die "sh boot: marks"
B=$(cat /proc/sys/kernel/random/boot_id)
for f in stepped rebooted reinstalled; do sed -i "s/$B/00000000-0000-4000-8000-0000000000bb/g" "$STATE/tx/$RID/$f"; done
rc=0
sh "$SH" --pending "$M" --at-boot > "$S/sh2.out" 2>&1 || rc=$?
[ $rc = 0 ] && [ ! -e "$M" ] && [ -f "$STATE/tx/$RID/completed" ] || { cat "$S/sh2.out"; die "sh boot: after the reboot (exit $rc)"; }
grep -q '^packages: hostgraph-testpkg 1.0 reinstalled' "$S/sh2.out" && { cat "$S/sh2.out"; die "sh boot: reinstalled again"; }
grep -q "without the binary it is not verified again after that boot: no file pass" "$S/sh2.out" || { cat "$S/sh2.out"; die "sh boot: the report does not say the files were not verified again"; }
systemctl stop hostgraph-testpkg.service > /dev/null 2>&1 || true
systemctl daemon-reload
pkgstate > "$S/after"
diff "$S/before" "$S/after" || die "sh boot: package state differs"

# The supervised reinstall: a part of the rollback, rolled back first by a
# rollback of the rollback, which brings back the session's end state.
printf orig > "$E/own"
cp "$PKGS/hostgraph-testpkg_1.0_all.deb" /var/cache/apt/archives/
systemctl reset-failed hostgraph-testpkg.service > /dev/null 2>&1 || true
hg --max-copy-size 1048576 -- bash -c "echo '# local' >> /etc/hostgraph-testpkg/testpkg.conf; printf session > $E/own; dpkg -i --force-confold $PKGS/hostgraph-testpkg_2.0_all.deb && systemctl stop hostgraph-testpkg.service" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "parts: upgrade failed"; }
rm -f /var/cache/apt/archives/hostgraph-testpkg_1.0_all.deb
TX=$(basename "$(txdir)")
pkgstate > "$S/end"
rc=0
rb "$TX" > "$S/rb.out" 2>&1 || rc=$?
[ $rc = 0 ] || { cat "$S/rb.out"; die "parts: rollback exit $rc"; }
RID=$(sed -n 's/^rollback transaction \([^ ]*\) .*/\1/p' "$S/rb.out")
PART=$(sed -n 's/^packages: the reinstall of hostgraph-testpkg ran supervised, as transaction \([^ ]*\) .*/\1/p' "$S/rb.out")
[ -n "$RID" ] && [ -n "$PART" ] || { cat "$S/rb.out"; die "parts: no rollback or part transaction in the report"; }
pkgstate > "$S/after"
diff "$S/before" "$S/after" || { cat "$S/rb.out"; die "parts: package state differs after the rollback"; }
[ "$(cat "$E/own")" = orig ] || die "parts: own file not back"
RID=$RID PART=$PART pycheck <<'PY'
import os
st = os.path.dirname(tx.dir)
rb = Tx(os.path.join(st, env('RID')))
pt = Tx(os.path.join(st, env('PART')))
assert rb.meta['kind'] == 'rollback' and rb.meta['parts'] == [env('PART')], rb.meta.get('parts')
assert pt.meta['kind'] == 'trace' and pt.meta['part_of'] == env('RID') and pt.meta['status'] == 'finished', pt.meta
assert pt.meta['command'][:4] == ['/usr/bin/dpkg', '-i', '--force-confold', '--force-confdef'], pt.meta['command']
# dpkg replaced big.bin (the 2.0 file, left by the rollback): saved this time.
big = [e for e in pt.events if e.get('path') == '/usr/share/hostgraph-testpkg/big.bin']
assert big and not [e for e in big if e['op'] == 'uncaptured'], big
assert [e for e in pt.events if e['op'] == 'exec' and e['chain'][-1] == 'dpkg'], 'no dpkg exec'
PY
"$HG_BIN" show --state-dir "$STATE" "$PART" > "$S/show.txt"
grep -q "^part of  rollback $RID " "$S/show.txt" || { cat "$S/show.txt"; die "parts: show of the part"; }
nopartrb() { # no rollback of PART has run
    ! grep -l "\"rolls_back\":\"$PART\"" "$STATE"/tx/*/meta.json > /dev/null 2>&1 || die "parts: $1: the part was rolled back"
}
# Refusals come before the parts: --to (a rollback has no checkpoints).
rc=0
rb "$RID" --to 1 > "$S/to.out" 2>&1 || rc=$?
[ $rc = 2 ] || { cat "$S/to.out"; die "parts: --to: exit $rc, want 2"; }
nopartrb "--to"
# A conflict outside the parts' paths stops everything before the parts.
mv "$E/own" "$E/own.x"
rc=0
rb "$RID" > "$S/block.out" 2>&1 || rc=$?
[ $rc = 3 ] || { cat "$S/block.out"; die "parts: blocking conflict: exit $rc, want 3"; }
grep -q "^  rollback ${RID##*-} has 1 part .* nothing was changed, the parts included$" "$S/block.out" || { cat "$S/block.out"; die "parts: no note on the parts"; }
nopartrb "blocking conflict"
mv "$E/own.x" "$E/own"
# Dry run and --json name the part; neither changes anything.
rb "$RID" --dry-run > "$S/dry.out" 2>&1 || { cat "$S/dry.out"; die "parts: dry run failed"; }
grep -q "hostgraph rollback ${PART##*-} --dry-run" "$S/dry.out" || { cat "$S/dry.out"; die "parts: dry run does not name the part"; }
rc=0
rb "$RID" --json > "$S/json.out" 2>&1 || rc=$?
[ $rc = 2 ] || { cat "$S/json.out"; die "parts: --json with parts pending: exit $rc, want 2"; }
nopartrb "dry run, --json"
# A second part that changes a file the rollback put back in place (as a
# maintainer script would: chmod, append).
"$HG_BIN" trace --state-dir "$STATE" --part-of "$RID" -- sh -c "chmod 640 /etc/hostgraph-testpkg/testpkg.conf && echo '# by a maintainer script' >> /etc/hostgraph-testpkg/testpkg.conf" > "$S/part2.out" 2>&1 || { cat "$S/part2.out"; die "parts: second part failed"; }
PART2=$(basename "$(txdir)")
# A change after the dpkg part to a file it replaced: its rollback stops
# (exit 3) after the newer part went back, and the rollback itself is not
# touched; --force then goes through.
echo later >> /usr/share/hostgraph-testpkg/one.txt
rc=0
rb "$RID" > "$S/rb2.out" 2>&1 || rc=$?
[ $rc = 3 ] || { cat "$S/rb2.out"; die "parts: a part's conflict: exit $rc, want 3"; }
grep -q "^rolling back ${PART2##*-} first: a part of rollback ${RID##*-} " "$S/rb2.out" || { cat "$S/rb2.out"; die "parts: the newest part was not rolled back first"; }
grep -q "^hostgraph: rollback of ${RID##*-} stopped: the rollback of its part ${PART##*-} ended with exit 3; nothing of ${RID##*-} itself changed$" "$S/rb2.out" || { cat "$S/rb2.out"; die "parts: no stop line"; }
! grep -q "maintainer script" /etc/hostgraph-testpkg/testpkg.conf || die "parts: the second part is not rolled back"
grep -q '^later$' /usr/share/hostgraph-testpkg/one.txt || die "parts: one.txt changed by a stopped rollback"
# The rollback of the rollback: the remaining part first, killed in the
# part's rollback (its marker durable, nothing acted on); `recover`
# finishes the part and prints the command that finishes the rest (from
# the hint in /var/lib/hostgraph/pending-parts, also when no marker is
# left), which then rolls back the rollback itself (the part is not
# rolled back again).
rc=0
rb "$RID" --force --test-crash-in-part --test-crash-at before-units > "$S/rb3a.out" 2>&1 || rc=$?
[ $rc = 137 ] || { cat "$S/rb3a.out"; die "parts: crash in the part's rollback: exit $rc, want 137"; }
grep -q "^rolling back ${PART##*-} first: a part of rollback ${RID##*-} " "$S/rb3a.out" || { cat "$S/rb3a.out"; die "parts: the part was not rolled back first"; }
! grep -q "^rolling back ${PART2##*-} first" "$S/rb3a.out" || die "parts: the second part again"
rc=0
"$HG_BIN" recover > "$S/recover2.out" 2>&1 || rc=$?
cat "$S/recover2.out"
[ $rc = 0 ] || die "parts: recover: exit $rc"
CMD=$(sed -n 's/^hostgraph: recover: .* finish it with: //p' "$S/recover2.out")
[ "$CMD" = "hostgraph rollback --state-dir $STATE ${RID##*-} --force" ] || die "parts: recover printed no command or another one: $CMD"
grep -q "^hostgraph: recover: resuming rollback .* of ${PART##*-} " "$S/recover2.out" || die "parts: recover did not resume the part's rollback"
[ -z "$(ls -A /var/lib/hostgraph/pending 2>/dev/null | grep -v '^\.')" ] || die "parts: a pending marker left after recover"
# No marker now (the part is rolled back, the rollback itself has not
# started): the durable hint still makes recover print the command.
rc=0
"$HG_BIN" recover > "$S/recover2b.out" 2>&1 || rc=$?
cat "$S/recover2b.out"
[ $rc = 0 ] && grep -qF "finish it with: $CMD" "$S/recover2b.out" || die "parts: recover without a marker: exit $rc or no command"
rc=0
"$HG_BIN" ${CMD#hostgraph } > "$S/rb3.out" 2>&1 || rc=$?
[ $rc = 0 ] || { cat "$S/rb3.out"; die "parts: rollback of the rollback: exit $rc"; }
cat "$S/rb.out" "$S/rb2.out" "$S/rb3a.out" "$S/rb3.out"
! grep -q "first: a part of rollback" "$S/rb3.out" || { cat "$S/rb3.out"; die "parts: a part rolled back again"; }
rc=0
"$HG_BIN" recover > "$S/recover3.out" 2>&1 || rc=$?
[ $rc = 0 ] && ! grep -q "finish it with" "$S/recover3.out" || { cat "$S/recover3.out"; die "parts: recover after the rollback finished"; }
[ ! -e "/var/lib/hostgraph/pending-parts/$RID" ] || die "parts: the hint is left"
pkgstate > "$S/after2"
diff "$S/end" "$S/after2" || { cat "$S/rb3.out"; die "parts: not the session's end state after the rollback of the rollback"; }
grep -qx '# local' /etc/hostgraph-testpkg/testpkg.conf || die "parts: the session's conffile edit is not back"
[ "$(cat "$E/own")" = session ] || die "parts: own file not as the session left it"
! systemctl is-active --quiet hostgraph-testpkg.service || { cat "$S/rb3.out"; die "parts: the service runs (inactive at the session's end)"; }
# A second run: the parts are rolled back already, nothing to do.
rc=0
rb "$RID" > "$S/rb4.out" 2>&1 || rc=$?
[ $rc = 0 ] && ! grep -q "first: a part of rollback" "$S/rb4.out" || { cat "$S/rb4.out"; die "parts: rerun: exit $rc or a part again"; }
