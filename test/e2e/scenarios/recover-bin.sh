# The boot unit owns its binary (phase 3 step 2):
# 1. `recover --install-unit` copies the binary to
#    /var/lib/hostgraph/bin/hostgraph (root's, 0755) and the unit runs that
#    copy first, then the installing binary, then rollback.sh.
# 2. A rollback killed mid-way whose binary is then deleted: the unit's
#    copy finishes it (not rollback.sh).
# 3. A copy that does not run (fails `--version`): the next candidate, the
#    installing binary, finishes it.
# 4. Copy and binary both gone: `rollback.sh --pending` finishes it.
# 5. An older binary's rollback keeps a newer copy and says so; its
#    `recover --install-unit` replaces it; a newer binary's rollback
#    replaces an older copy. (Older and newer: the binary with its version
#    string patched in place, same length.)
# 6. A session under another --state-dir cannot write beneath
#    /var/lib/hostgraph (spike 1d's rule): `denied`, the copy unchanged
#    (overwritten, moved away, removed: the reason an armed `try` at boot
#    without its binary needs a cause outside the session).
# 7. Version skew (the boot split, phase 3 step 5): an early unit written
#    by a binary without the split, no late unit, an unattended rollback
#    interrupted. The early part installs the late unit and queues it; the
#    late part finishes the rollback.
source "$E2E/lib.sh"
setup recover-bin
PENDING=/var/lib/hostgraph/pending
COPY=/var/lib/hostgraph/bin/hostgraph
UNIT=/etc/systemd/system/hostgraph-recover.service
[ -d /run/systemd/system ] || skip "not systemd"
CLEANUP_HOOK='grep -l "^state_dir=$S/" $PENDING/* 2>/dev/null | xargs -r rm -f
"$HG_BIN" recover --install-unit > /dev/null 2>&1 || true'
BIN=$(readlink -f "$HG_BIN")
D=$E/demo
mkdir -p "$D" "$S/bin"
for i in 1 2 3 4 5; do printf 'v%s\n' "$i" > "$D/f$i.conf"; done
treefp "$D" > "$S/before.fp"
WORK="cd $D; for i in 1 2 3 4 5; do sed -i s/v/w/ f\$i.conf; done; echo new > g.conf"

session() { # NAME: a fresh state dir, the session, TX
    STATE=$S/$1; export STATE
    hg -- bash -c "$WORK" > /dev/null || die "$1: session failed"
    TX=$(basename "$(txdir)"); export TX
}
newest_rb() { ls "$STATE/tx" | LC_ALL=C sort | grep -v "^$TX\$" | tail -n 1; }
crashed() { # NAME BINARY: the rollback, killed at a failpoint after its first actions
    local rc=0
    "$2" rollback --state-dir "$STATE" "$TX" --test-crash-at after-wal:2 > "$S/$1.rb" 2>&1 || rc=$?
    [ $rc != 0 ] || { cat "$S/$1.rb"; die "$1: the rollback was not killed"; }
    grep -lq "^state_dir=$STATE\$" $PENDING/* 2>/dev/null || die "$1: no pending marker after the kill"
}
boot_unit() { # NAME: run the boot units as the boot would (early, then late)
    systemctl start hostgraph-recover.service || die "$1: the unit failed: $(journalctl -u hostgraph-recover.service -n 8 --no-pager 2>&1)"
    systemctl start hostgraph-recover-late.service || die "$1: the late unit failed: $(journalctl -u hostgraph-recover-late.service -n 8 --no-pager 2>&1)"
    ! grep -lq "^state_dir=$STATE\$" $PENDING/* 2>/dev/null || die "$1: marker left"
    treefp "$D" | diff "$S/before.fp" - >&2 || die "$1: tree differs"
}
by_binary() { # NAME
    local rid; rid=$(newest_rb)
    [ ! -e "$STATE/tx/$rid/completed" ] || die "$1: finished by rollback.sh, not by a binary"
    # Two resumes: the early part, the late part (the boot split).
    python3 -c 'import json,sys; m=json.load(open(sys.argv[1])); assert m["status"]=="finished" and m.get("resumes",0)==2, (m["status"], m.get("resumes"))' \
        "$STATE/tx/$rid/meta.json" || die "$1: not finished by the two parts"
}

# 1. The copy and the unit.
"$HG_BIN" recover --install-unit
cmp -s "$COPY" "$BIN" || die "the copy differs from the binary after recover --install-unit"
[ "$(stat -c '%u %g %a %F' "$COPY")" = "0 0 755 regular file" ] || die "copy: $(stat -c '%u %g %a %F' "$COPY")"
[ "$(stat -c '%u %a' "${COPY%/*}")" = "0 755" ] || die "bin/: $(stat -c '%u %a' "${COPY%/*}")"
grep -qF "for B in \"$COPY\" \"$BIN\"; do if [ -x \"\$\$B\" ] && \"\$\$B\" --version" "$UNIT" || { grep ExecStart "$UNIT"; die "the unit does not try the copy first"; }
out=$("$HG_BIN" recover --install-unit 2>&1)
[ -z "$out" ] || die "a second install-unit changed something: $out"

# 2. The binary that ran the rollback is deleted: the copy finishes it.
cp "$HG_BIN" "$S/bin/hostgraph"
session copy
crashed copy "$S/bin/hostgraph"
rm -f "$S/bin/hostgraph"
cp "$UNIT" "$S/unit.before"
boot_unit copy
by_binary copy
# The copy resumed it and left the unit as it was (it still names the
# binary that installed it as the copy's fallback).
cmp -s "$UNIT" "$S/unit.before" || { diff "$S/unit.before" "$UNIT"; die "2: the copy rewrote the boot unit"; }
echo "2: finished by the unit's copy"

# 3. A copy that does not run: the installing binary finishes it.
cp "$HG_BIN" "$S/bin/hostgraph"
session norun
crashed norun "$S/bin/hostgraph"
printf '#!/bin/sh\nexit 1\n' > "$COPY"
boot_unit norun
by_binary norun
# The resumed rollback put its binary back at the copy's path (the script
# there is no hostgraph binary: replaced whatever its version).
cmp -s "$COPY" "$BIN" || die "3: the resumed rollback did not replace a copy that does not run"
echo "3: a copy that does not run: finished by the installing binary, which replaced it"

# 4. Both gone: rollback.sh.
session script
crashed script "$S/bin/hostgraph"
rm -f "$S/bin/hostgraph" "$COPY"
boot_unit script
rid=$(newest_rb)
[ "$(sed -n 's/^status=//p' "$STATE/tx/$rid/completed" 2>/dev/null)" = finished ] || die "4: not finished by rollback.sh"
echo "4: copy and binary gone: finished by rollback.sh"
"$HG_BIN" recover --install-unit > /dev/null 2>&1
cmp -s "$COPY" "$BIN" || die "4: install-unit did not restore the copy"

# 5. The version rule.
V=$("$HG_BIN" --version | awk '{print $2}')
mkdir -p "$S/old" "$S/new"
python3 - "$BIN" "$V" "$S/old/hostgraph" "$S/new/hostgraph" <<'PY' || die "cannot patch the version"
import re, sys
src, v, old, new = sys.argv[1:5]
b = open(src, "rb").read()
core = re.match(r"\d+\.\d+\.\d+", v).group(0)
o = re.sub(r"\d", "0", core) + v[len(core):]
n = re.sub(r"\d", "9", core) + v[len(core):]
assert o != v and n != v and len(o) == len(v) == len(n), (v, o, n)
assert b.count(v.encode()) >= 1
for dst, w in ((old, o), (new, n)):
    open(dst, "wb").write(b.replace(v.encode(), w.encode()))
PY
chmod 755 "$S/old/hostgraph" "$S/new/hostgraph"
VO=$("$S/old/hostgraph" --version | awk '{print $2}')
VN=$("$S/new/hostgraph" --version | awk '{print $2}')
[ "$VO" != "$V" ] && [ "$VN" != "$V" ] || die "patched versions: $VO $VN (from $V)"
session older
"$S/old/hostgraph" rollback --state-dir "$STATE" "$TX" > "$S/older.rb" 2>&1 || { cat "$S/older.rb"; die "5: the older binary's rollback failed"; }
grep -q "^hostgraph: kept $COPY ($V, newer than this binary's $VO;" "$S/older.rb" || { cat "$S/older.rb"; die "5: the older binary does not say it kept the copy"; }
cmp -s "$COPY" "$BIN" || die "5: the older binary replaced a newer copy"
"$S/old/hostgraph" recover --install-unit 2>&1 | qgrep "copied this binary ($VO)" || die "5: explicit install-unit of the older binary did not copy"
cmp -s "$COPY" "$S/old/hostgraph" || die "5: the copy is not the older binary after its install-unit"
session newer
"$S/new/hostgraph" rollback --state-dir "$STATE" "$TX" > "$S/newer.rb" 2>&1 || { cat "$S/newer.rb"; die "5: the newer binary's rollback failed"; }
grep -q "^hostgraph: copied this binary ($VN) to $COPY" "$S/newer.rb" || { cat "$S/newer.rb"; die "5: the newer binary did not replace an older copy"; }
cmp -s "$COPY" "$S/new/hostgraph" || die "5: the copy is not the newer binary"
"$HG_BIN" recover --install-unit > /dev/null 2>&1
cmp -s "$COPY" "$BIN" || die "5: install-unit did not restore the copy"
echo "5: older keeps a newer copy, explicit install replaces it, newer replaces an older one"

# 6. The guard, with the state dir elsewhere.
STATE=$S/guard; export STATE
hg -- sh -c '
  touch /var/lib/hostgraph/hg-e2e-planted && echo "create succeeded"
  mkdir /var/lib/hostgraph/hg-e2e-dir && echo "mkdir succeeded"
  echo x > /var/lib/hostgraph/bin/hostgraph && echo "overwrite succeeded"
  mv /var/lib/hostgraph/bin/hostgraph /var/tmp/hg-e2e-stolen && echo "mv succeeded"
  rm -f /var/lib/hostgraph/bin/hostgraph && echo "rm succeeded"
  true' > "$S/guard.out" 2>&1
cat "$S/guard.out"
! grep -q succeeded "$S/guard.out" || die "6: a mutation beneath /var/lib/hostgraph went through"
[ ! -e /var/lib/hostgraph/hg-e2e-planted ] && [ ! -e /var/lib/hostgraph/hg-e2e-dir ] || die "6: entries created"
cmp -s "$COPY" "$BIN" || die "6: the session changed the copy"
pycheck <<'PY'
d = [e for e in tx.events if e['op'] == 'denied']
assert len(d) == 5, [(e['for'], e['path']) for e in d]
# The boot unit's copy: overwritten, moved away, removed: all denied.
assert len([e for e in d if e['path'] == '/var/lib/hostgraph/bin/hostgraph']) == 3, [(e['for'], e['path']) for e in d]
assert all(e['path'].startswith('/var/lib/hostgraph/') for e in d), d
assert all(e['reason'] == "Hostgraph's own directory is off-limits to the session" for e in d), d
assert tx.meta['status'] == 'finished'
PY

# 7. Version skew.
LATE=/etc/systemd/system/hostgraph-recover-late.service
LATE_WANTS=/etc/systemd/system/multi-user.target.wants/hostgraph-recover-late.service
"$HG_BIN" recover --install-unit > /dev/null 2>&1
session skew
rc=0; "$HG_BIN" rollback --state-dir "$STATE" "$TX" --unattended expired --test-crash-at before-units > "$S/skew.rb" 2>&1 || rc=$?
[ $rc = 137 ] || { cat "$S/skew.rb"; die "7: not killed (exit $rc)"; }
# The phase-2 single unit: no late unit, no link.
sed -i 's/^Description=.*/Description=Hostgraph: resume interrupted rollbacks/' "$UNIT"
rm -f "$LATE" "$LATE_WANTS"
systemctl daemon-reload
systemctl start hostgraph-recover.service || die "7: the early unit failed"
[ -f "$LATE" ] && [ -L "$LATE_WANTS" ] || die "7: the early part did not install the late unit"
for _ in $(seq 60); do grep -lq "^state_dir=$STATE\$" $PENDING/* 2>/dev/null || break; sleep 0.5; done
! grep -lq "^state_dir=$STATE\$" $PENDING/* 2>/dev/null || die "7: marker left: $(journalctl -u hostgraph-recover-late.service -n 8 --no-pager 2>&1)"
treefp "$D" | diff "$S/before.fp" - >&2 || die "7: tree differs"
journalctl -u hostgraph-recover-late.service --since "-2min" -o cat --no-pager | qgrep "late part" || die "7: not finished by the late unit"
"$HG_BIN" recover --install-unit > /dev/null 2>&1
echo "7: an early unit without the split: the late unit installed, queued, and it finished the rollback"
