# Package rollback: an upgrade 1.0 -> 2.0 with the conffile edited in the
# session and big.bin (2 MiB) over --max-copy-size: its original is not
# saved, so session end keeps the 1.0 .deb from apt's archive cache and
# records big.bin's member in it (sha256, size, mtime; D24). The
# rollback puts big.bin back from that member, with the recorded
# metadata (binary and rollback.sh), listed apart as "restored from the
# package archive"; no `dpkg -i`. At boot the early part leaves it to the
# late part, which puts it back and wants the reboot.
source "$E2E/lib.sh"
setup rb-pkg-upgrade
pkg_setup
dpkg -i "$PKGS/hostgraph-testpkg_1.0_all.deb" > /dev/null
systemctl stop hostgraph-testpkg.service
pkgstate > "$S/before"
BIG=/usr/share/hostgraph-testpkg/big.bin
BIGSHA=$(sha256sum < "$BIG" | cut -d' ' -f1)
bigback() { # big.bin is the 1.0 file, with its recorded metadata
    [ "$(sha256sum < "$BIG" | cut -d' ' -f1)" = "$BIGSHA" ] || die "$1: big.bin is not the 1.0 content"
    [ "$(stat -c '%a %u %g %h' "$BIG")" = "644 0 0 1" ] || { stat "$BIG"; die "$1: big.bin's metadata"; }
    ! dpkg --verify hostgraph-testpkg | grep -q "$BIG\$" || die "$1: dpkg --verify reports big.bin"
}

for how in binary sh; do
    cp "$PKGS/hostgraph-testpkg_1.0_all.deb" /var/cache/apt/archives/
    systemctl reset-failed hostgraph-testpkg.service > /dev/null 2>&1 || true
    hg --max-copy-size 1048576 -- bash -c "echo '# local' >> /etc/hostgraph-testpkg/testpkg.conf; dpkg -i --force-confold $PKGS/hostgraph-testpkg_2.0_all.deb && systemctl stop hostgraph-testpkg.service" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "upgrade failed"; }
    rm -f /var/cache/apt/archives/hostgraph-testpkg_1.0_all.deb
    TX=$(basename "$(txdir)")
    [ "$(dpkg-query -W -f '${Version}' hostgraph-testpkg)" = 2.0 ] || die "not upgraded"
    BIGSHA=$BIGSHA pycheck <<'PY'
import hashlib, os
pk = tx.meta['packages']
assert pk['changes'] == [{'kind': 'upgraded', 'name': 'hostgraph-testpkg', 'arch': 'all', 'from': '1.0',
                          'from_state': 'installed', 'to': '2.0', 'to_state': 'installed'}], pk
[d] = pk['debs']
assert d['path'] == '/usr/share/hostgraph-testpkg/big.bin' and d['source'] == 'archives' and d['error'] is None, d
assert d['deb'] == 'debs/hostgraph-testpkg_1.0_all.deb', d
data = open(os.path.join(tx.dir, d['deb']), 'rb').read()
assert hashlib.sha256(data).hexdigest() == d['sha256']
[u] = [e for e in tx.events if e['op'] == 'uncaptured' and e.get('path') == '/usr/share/hostgraph-testpkg/big.bin']
[mb] = d['members']
assert mb['path'] == u['path'] and mb['member'] == './usr/share/hostgraph-testpkg/big.bin' and mb['data'] == mb['member'], mb
assert mb['sha256'] == env('BIGSHA') and mb['size'] == u['before']['size'] and mb['mtime'] == u['before']['mtime'], (mb, u['before'])
assert mb.get('error') is None, mb
PY
    rc=0
    if [ $how = binary ]; then
        rb "$TX" --dry-run > "$S/dry.out" 2>&1 || { cat "$S/dry.out"; die "binary: dry run"; }
        grep -q "^  $BIG  (hostgraph-testpkg 1.0)\$" "$S/dry.out" || { cat "$S/dry.out"; die "binary: the dry run does not list big.bin as from the package archive"; }
        # --json: one JSON document, the packages in it.
        rb "$TX" --json > "$S/rb.out" 2> "$S/rb.err" || rc=$?
        [ $rc = 0 ] || { cat "$S/rb.out" "$S/rb.err"; die "binary: rollback exit $rc"; }
        python3 - "$S/rb.out" <<'PY' || { cat "$S/rb.out"; die "binary: --json output"; }
import json, sys
r = json.load(open(sys.argv[1]))
ext = [s for s in r['steps'] if s.get('from_package')]
assert len(ext) == 1 and ext[0]['path'] == '/usr/share/hostgraph-testpkg/big.bin' and ext[0]['status'] == 'ran', ext
fp = ext[0]['from_package']
assert fp['package'] == 'hostgraph-testpkg' and fp['version'] == '1.0' and fp['deb'] == 'debs/hostgraph-testpkg_1.0_all.deb', fp
assert r['packages']['not_saved'] == [] and 'reinstall' not in r['packages'], r['packages']
assert r['packages']['dpkg_query'] == 'as before' and r['packages']['dpkg_verify_problems'] == [] and r['exit'] == 0, r['packages']
PY
    else
        sh "$(txdir)/rollback.sh" > "$S/rb.out" 2>&1 || rc=$?
        [ $rc = 0 ] || { cat "$S/rb.out"; die "sh: rollback exit $rc"; }
        grep -qx "  $BIG  (hostgraph-testpkg 1.0)" "$S/rb.out" || { cat "$S/rb.out"; die "sh: big.bin is not listed as from the package archive"; }
    fi
    ! grep -v 'apt-get install --reinstall' "$S/rb.out" | grep -q reinstall || { cat "$S/rb.out"; die "$how: a reinstall"; }
    ! systemctl is-active --quiet hostgraph-testpkg.service || { cat "$S/rb.out"; die "$how: the service runs after the rollback"; }
    [ -z "$(ls -A /var/lib/hostgraph/pending 2>/dev/null)" ] || die "$how: a pending marker left"
    pkgstate > "$S/after"
    diff "$S/before" "$S/after" || { cat "$S/rb.out"; die "$how: package state differs after the rollback"; }
    bigback "$how"
    grep -qx 'setting = 1' /etc/hostgraph-testpkg/testpkg.conf || die "$how: conffile not back"
done

# The service runs through an upgrade that changes its package's files, and
# through the removal of one of them: the dry run names its restart (the
# package's file list is then the session's, a removed file is not there).
systemctl start hostgraph-testpkg.service
for how in binary sh; do
    for s in "dpkg -i --force-confold $PKGS/hostgraph-testpkg_2.0_all.deb" "rm /usr/share/hostgraph-testpkg/one.txt"; do
        [ "$how $s" != "sh rm /usr/share/hostgraph-testpkg/one.txt" ] || continue   # not a candidate of rollback.sh
        # (No start limit: each round restarts it more than once.)
        systemctl reset-failed hostgraph-testpkg.service 2> /dev/null || true
        hg -- bash -c "$s" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "running: [$s] failed"; }
        systemctl is-active --quiet hostgraph-testpkg.service || die "running: the service does not run after [$s]"
        systemctl reset-failed hostgraph-testpkg.service 2> /dev/null || true
        TX=$(basename "$(txdir)")
        if [ $how = binary ]; then same_restarts "running, $s" rb "$TX"; else same_restarts "running, sh, $s" sh "$(txdir)/rollback.sh"; fi
        [ $RC = 0 ] || { cat "$S/rb.out"; die "running $how: [$s]: exit $RC"; }
        [ "$(cut -d' ' -f1,2 "$S/dry.restarts")" = "restart hostgraph-testpkg.service" ] || bad "running $how: [$s]: the dry run does not name the restart"
        cat "$S/dry.restarts"
    done
done
no_bad
systemctl stop hostgraph-testpkg.service

# At boot (another boot, faked: the session's boot id in meta.json): the
# rollback is killed before its first step; `recover --boot`, the early
# part, puts the other files back but not big.bin (the late part's, D24)
# and does not reboot; `recover --late` puts big.bin back, counted as a
# change, and wants the reboot (`--test-crash-at no-reboot`: not
# requested); after it (the marks moved to an earlier boot) the late part
# finds nothing to do and finishes.
cp "$PKGS/hostgraph-testpkg_1.0_all.deb" /var/cache/apt/archives/
systemctl reset-failed hostgraph-testpkg.service > /dev/null 2>&1 || true
hg --max-copy-size 1048576 -- dpkg -i --force-confold "$PKGS/hostgraph-testpkg_2.0_all.deb" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "upgrade failed"; }
rm -f /var/cache/apt/archives/hostgraph-testpkg_1.0_all.deb
systemctl stop hostgraph-testpkg.service
TX=$(basename "$(txdir)")
fakeboot() {
python3 - "$STATE/tx/$1/meta.json" <<'PY'
import json, sys
p = sys.argv[1]; m = json.load(open(p))
m['host']['boot_id'] = '00000000-0000-0000-0000-0000000000aa'
json.dump(m, open(p, 'w'))
PY
}
fakeboot "$TX"
rc=0
rb "$TX" --test-crash-at before-units > "$S/rb.out" 2>&1 || rc=$?
[ $rc = 137 ] || { cat "$S/rb.out"; die "boot: rollback exit $rc, want the kill (137)"; }
RID=$(basename "$(grep -lx "rolls_back=$TX" /var/lib/hostgraph/pending/* | head -n 1)")
"$HG_BIN" recover --boot --test-crash-at no-reboot > "$S/recover.out" 2>&1 || true
grep -q "early part done: .*package files from kept .debs are put back in the late part" "$S/recover.out" || { cat "$S/recover.out"; die "boot: the early part did not leave big.bin to the late part"; }
grep -q "test: the reboot is not requested" "$S/recover.out" && { cat "$S/recover.out"; die "boot: the early part rebooted before the late part"; }
dpkg --verify hostgraph-testpkg | grep -q "$BIG\$" || die "boot: big.bin should still differ after the early part"
[ "$(dpkg-query -W -f '${Version}' hostgraph-testpkg)" = 1.0 ] || die "boot: the early part did not put the package database back"
rc=0
"$HG_BIN" recover --late --test-crash-at no-reboot > "$S/rb.out" 2>&1 || rc=$?
[ $rc = 0 ] || { cat "$S/rb.out"; die "boot: recover --late exit $rc"; }
grep -qx "  $BIG  (hostgraph-testpkg 1.0)" "$S/rb.out" || { cat "$S/rb.out"; die "boot: the late part did not put big.bin back"; }
grep -q "test: the reboot is not requested" "$S/rb.out" || { cat "$S/rb.out"; die "boot: no reboot after the late part changed big.bin"; }
bigback boot
B=$(cat /proc/sys/kernel/random/boot_id)
for f in early files_done stepped rebooted; do
    [ -f "$STATE/tx/$RID/$f" ] && sed -i "s/$B/00000000-0000-4000-8000-0000000000bb/g" "$STATE/tx/$RID/$f"
done
rc=0
"$HG_BIN" recover --late --test-crash-at no-reboot > "$S/rb2.out" 2>&1 || rc=$?
[ $rc = 0 ] && [ ! -e "/var/lib/hostgraph/pending/$RID" ] || { cat "$S/rb2.out"; die "boot: after the reboot (exit $rc)"; }
grep -q "test: the reboot is not requested" "$S/rb2.out" && { cat "$S/rb2.out"; die "boot: rebooted again after a clean boot"; }
systemctl daemon-reload
pkgstate > "$S/after"
diff "$S/before" "$S/after" || die "boot: package state differs"
bigback "boot, after the reboot"

# The same at boot without the binary: rollback.sh --pending --at-boot
# puts the files back, big.bin from the .deb, and wants the reboot (exit
# 6); after it its rerun finds everything done and finishes (exit 0).
cp "$PKGS/hostgraph-testpkg_1.0_all.deb" /var/cache/apt/archives/
systemctl reset-failed hostgraph-testpkg.service > /dev/null 2>&1 || true
hg --max-copy-size 1048576 -- dpkg -i --force-confold "$PKGS/hostgraph-testpkg_2.0_all.deb" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "sh boot: upgrade failed"; }
rm -f /var/cache/apt/archives/hostgraph-testpkg_1.0_all.deb
systemctl stop hostgraph-testpkg.service
TX=$(basename "$(txdir)")
fakeboot "$TX"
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
grep -qx "  $BIG  (hostgraph-testpkg 1.0)" "$S/sh.out" || { cat "$S/sh.out"; die "sh boot: big.bin not from the package archive"; }
bigback "sh boot"
B=$(cat /proc/sys/kernel/random/boot_id)
for f in stepped rebooted; do sed -i "s/$B/00000000-0000-4000-8000-0000000000bb/g" "$STATE/tx/$RID/$f"; done
rc=0
sh "$SH" --pending "$M" --at-boot > "$S/sh2.out" 2>&1 || rc=$?
[ $rc = 0 ] && [ ! -e "$M" ] && [ -f "$STATE/tx/$RID/completed" ] || { cat "$S/sh2.out"; die "sh boot: after the reboot (exit $rc)"; }
systemctl daemon-reload
pkgstate > "$S/after"
diff "$S/before" "$S/after" || die "sh boot: package state differs"
bigback "sh boot, after the reboot"
# A rollback rollback.sh finished cannot be rolled back (no log): refused.
for a in --dry-run --script ""; do
    rc=0
    rb "$RID" $a > "$S/rbrb.out" 2>&1 || rc=$?
    [ $rc = 2 ] && grep -q "finished by rollback.sh, which keeps no log: it cannot be rolled back" "$S/rbrb.out" || { cat "$S/rbrb.out"; die "sh boot: rollback of the script-finished rollback ${a:-(run)}: exit $rc, want the refusal"; }
done
