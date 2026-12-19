# What a pending run does when it cannot do everything (phase 3 step 5's
# first half; docs/rollback.md -> Recovery at boot):
# 1. An unattended rollback (D17) interrupted before its first action;
#    `rollback.sh --pending` (no binary) goes on as it started: the
#    network object changed after the session is forced (an access
#    object), a file with a conflict is skipped, the package database
#    changed after the session leaves the package part; exit 4, the
#    marker goes (completed: incomplete).
# 2. A user-run rollback interrupted the same way, then a conflict:
#    `rollback.sh --pending` stops (exit 3), records `needs_person`,
#    removes the marker (the boot does not repeat it); `list` shows
#    needs_person; `hostgraph rollback --force` continues the same
#    rollback.
# 3. The same with `hostgraph recover --boot`.
source "$E2E/lib.sh"
setup rb-pending-stops
command -v nsenter >/dev/null || skip "no nsenter"
command -v nft >/dev/null || skip "no nft"
pkg_setup
netns_setup
D=$E/demo
mkdir -p "$D"
PD=/var/lib/hostgraph/pending
CLEANUP_HOOK="ip netns del $NETNS 2>/dev/null; for f in $PD/*; do grep -qx \"state_dir=\$(realpath $STATE)\" \"\$f\" 2>/dev/null && rm -f \"\$f\"; done; pkg_cleanup"

marker_of() { grep -lx "rolls_back=$1" $PD/* 2>/dev/null | head -n 1; }

# 1. Unattended, by rollback.sh --pending.
printf 'f1\n' > "$D/f.conf"
nshg -- sh -c "nft add table inet hgp; nft add chain inet hgp c; dpkg -i $PKGS/hostgraph-testpkg_1.0_all.deb > /dev/null; echo f2 > $D/f.conf" > "$S/session1.out" 2>&1 || { cat "$S/session1.out"; die "1: session failed"; }
TX=$(basename "$(txdir)")
dpkg -i --force-confold "$PKGS/hostgraph-testpkg_2.0_all.deb" > /dev/null
systemctl stop hostgraph-testpkg.service 2>/dev/null || true
nsrun nft add rule inet hgp c tcp dport 26 drop
echo f3 > "$D/f.conf"
rc=0; nsrb "$TX" --unattended expired --test-crash-at before-units > "$S/rb1.out" 2>&1 || rc=$?
[ $rc = 137 ] || { cat "$S/rb1.out"; die "1: not killed at before-units (exit $rc)"; }
M=$(marker_of "$TX")
[ -n "$M" ] && grep -qx 'unattended=expired' "$M" || die "1: the marker does not say unattended"
RID=$(basename "$M")
rc=0; nsrun sh "$STATE/tx/$TX/rollback.sh" --pending "$M" > "$S/sh1.out" 2>&1 || rc=$?
cat "$S/sh1.out"
[ $rc = 4 ] || die "1: rollback.sh --pending exit $rc, want 4"
! nsrun nft list table inet hgp > /dev/null 2>&1 || die "1: the network object was not forced"
[ "$(cat "$D/f.conf")" = f3 ] || die "1: the file with a conflict was overwritten"
[ "$(dpkg-query -W -f '${Version}' hostgraph-testpkg)" = 2.0 ] || die "1: the package changed"
grep -q "packages: the package database changed after the session (/var/lib/dpkg/status): the package steps and the files they cover were left, nothing was reinstalled" "$S/sh1.out" || die "1: the package part is not reported"
[ ! -e "$M" ] || die "1: the marker is left"
grep -qx 'status=incomplete' "$STATE/tx/$RID/completed" || die "1: no completed record"
[ ! -e "$STATE/tx/$RID/needs_person" ] || die "1: needs_person written"
pkg_cleanup
echo "1: unattended by rollback.sh: the network forced, the package part left, exit 4, marker gone"

# 2. A stop by rollback.sh --pending: a person is needed.
printf 'g1\n' > "$D/g.conf"
hg -- sh -c "echo g2 > $D/g.conf" > /dev/null 2>&1 || die "2: session failed"
TX2=$(basename "$(txdir)")
rc=0; rb "$TX2" --test-crash-at before-units > "$S/rb2.out" 2>&1 || rc=$?
[ $rc = 137 ] || { cat "$S/rb2.out"; die "2: not killed (exit $rc)"; }
M=$(marker_of "$TX2"); RID2=$(basename "$M")
echo g3 > "$D/g.conf"
rc=0; sh "$STATE/tx/$TX2/rollback.sh" --pending "$M" > "$S/sh2.out" 2>&1 || rc=$?
cat "$S/sh2.out"
[ $rc = 3 ] || die "2: exit $rc, want 3"
[ ! -e "$M" ] || die "2: the marker is left (the boot would repeat the stop)"
grep -qx 'exit_code=3' "$STATE/tx/$RID2/needs_person" || die "2: no needs_person record"
grep -q "a person is needed (exit 3)" "$S/sh2.out" || die "2: not said"
"$HG_BIN" list --state-dir "$STATE" --json > "$S/list2.json"
python3 - "$S/list2.json" "$RID2" <<'PY' || { cat "$S/list2.json"; die "2: list"; }
import json, sys
d = json.load(open(sys.argv[1]))
tx = d if isinstance(d, list) else d.get("transactions", d)
r = [t for t in tx if t["txid"] == sys.argv[2]]
assert r and r[0]["status"] == "needs_person", r
PY
"$HG_BIN" list --state-dir "$STATE" | grep "${RID2##*-}" | grep -q needs_person || die "2: list text"
rc=0; rb "$TX2" --force > "$S/rb2b.out" 2>&1 || rc=$?
cat "$S/rb2b.out"
[ $rc = 0 ] && [ "$(cat "$D/g.conf")" = g1 ] || die "2: --force exit $rc"
grep -q "resuming rollback ${RID2##*-}" "$S/rb2b.out" || die "2: not the same rollback"
echo "2: rollback.sh --pending stopped: needs_person, marker removed, continued by hand"

# 3. The same with recover --boot.
printf 'h1\n' > "$D/h.conf"
hg -- sh -c "echo h2 > $D/h.conf" > /dev/null 2>&1 || die "3: session failed"
TX3=$(basename "$(txdir)")
rc=0; rb "$TX3" --test-crash-at before-units > "$S/rb3.out" 2>&1 || rc=$?
[ $rc = 137 ] || die "3: not killed (exit $rc)"
M=$(marker_of "$TX3"); RID3=$(basename "$M")
echo h3 > "$D/h.conf"
rc=0; "$HG_BIN" recover --boot > "$S/rec3.out" 2>&1 || rc=$?
cat "$S/rec3.out"
[ $rc = 3 ] || die "3: recover --boot exit $rc, want 3"
[ ! -e "$M" ] || die "3: the marker is left"
grep -qx 'exit_code=3' "$STATE/tx/$RID3/needs_person" || die "3: no needs_person record"
grep -q "a person is needed; marker removed" "$S/rec3.out" || die "3: not said"
rc=0; rb "$TX3" --force > "$S/rb3b.out" 2>&1 || rc=$?
[ $rc = 0 ] && [ "$(cat "$D/h.conf")" = h1 ] || { cat "$S/rb3b.out"; die "3: --force exit $rc"; }
echo "3: recover --boot stopped: needs_person, marker removed, continued by hand"
