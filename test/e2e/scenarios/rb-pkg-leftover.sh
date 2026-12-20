# A package session that leaves a process running (D24 with phase 3 step
# 3): the upgrade 1.0 -> 2.0 with big.bin over --max-copy-size (the 1.0
# .deb in apt's cache) and a `sleep` left in the session's cgroup. The
# rollback stops it, so `stopped` exists while session end keeps the
# .deb and reads its members: that pass is not cancelled (only the
# downloads are), so the rollback puts big.bin back from the member,
# exit 0. Attended and unattended; the time from the rollback's start to
# its end is printed.
source "$E2E/lib.sh"
setup rb-pkg-leftover
pkg_setup
dpkg -i "$PKGS/hostgraph-testpkg_1.0_all.deb" > /dev/null
systemctl stop hostgraph-testpkg.service
BIG=/usr/share/hostgraph-testpkg/big.bin
SHA1=$(sha "$BIG")
CLEANUP_HOOK="pkg_cleanup; [ -n \"\${HGPID:-}\" ] && kill \"\$HGPID\" 2>/dev/null; true"
for mode in attended unattended; do
    STATE=$S/$mode; export STATE
    cp "$PKGS/hostgraph-testpkg_1.0_all.deb" /var/cache/apt/archives/
    systemctl reset-failed hostgraph-testpkg.service > /dev/null 2>&1 || true
    hg --max-copy-size 1048576 -- bash -c "dpkg -i --force-confold $PKGS/hostgraph-testpkg_2.0_all.deb > /dev/null && systemctl stop hostgraph-testpkg.service; nohup sleep 1000 > /dev/null 2>&1 &" > "$S/$mode.session" 2>&1 &
    HGPID=$!
    for i in $(seq 400); do
        TX=$(ls "$STATE/tx" 2>/dev/null | head -n 1) || TX=
        [ -n "$TX" ] && grep -q '"leftover_pids"' "$STATE/tx/$TX/meta.json" 2>/dev/null && break
        sleep 0.05
    done
    grep -q '"leftover_pids"' "$STATE/tx/$TX/meta.json" || { cat "$S/$mode.session"; die "$mode: no leftover_pids"; }
    # The .deb stays in apt's cache: session end runs only once the
    # rollback has stopped the leftover.
    [ "$(dpkg-query -W -f '${Version}' hostgraph-testpkg)" = 2.0 ] || die "$mode: not upgraded"
    t0=$(date +%s%N)
    rc=0
    if [ $mode = attended ]; then rb "$TX" > "$S/rb.out" 2>&1 || rc=$?; else rb "$TX" --unattended expired > "$S/rb.out" 2>&1 || rc=$?; fi
    t1=$(date +%s%N)
    wait "$HGPID" 2>/dev/null || true
    HGPID=
    rm -f /var/cache/apt/archives/hostgraph-testpkg_1.0_all.deb
    echo "$mode: rollback took $(( (t1 - t0) / 1000000 )) ms (exit $rc)"
    [ $rc = 0 ] || { cat "$S/rb.out"; die "$mode: rollback exit $rc"; }
    grep -qx "  $BIG  (hostgraph-testpkg 1.0)" "$S/rb.out" || { cat "$S/rb.out"; die "$mode: big.bin not from the package archive"; }
    [ "$(sha "$BIG")" = "$SHA1" ] || die "$mode: big.bin not back at 1.0"
    python3 - "$STATE/tx/$TX/meta.json" <<'PY' || die "$mode: the session's meta.json"
import json, sys
m = json.load(open(sys.argv[1]))
[d] = m['packages']['debs']
assert d['deb'] and d['members'] and all(x.get('error') is None for x in d['members']), d
assert m.get('end_reason') == 'leftovers_stopped', m.get('end_reason')
PY
    [ "$(dpkg-query -W -f '${Version}' hostgraph-testpkg)" = 1.0 ] || die "$mode: not back at 1.0"
done
echo "rb-pkg-leftover ok"
