# Units (docs/rollback.md -> Units). What the session did through
# systemctl (PID 1 makes the links, starts and stops units) goes back:
# enable, disable, mask, enable --runtime, start, stop. A drop-in the
# session added goes and its unit is restarted; a file it wrote in
# /run/systemd/system goes (run-config, same boot). A unit started during
# the session but not named by it (pulled in by a target) is reported and
# left. --no-units lists the unit actions and does none.
source "$E2E/lib.sh"
setup rb-units
[ -d /run/systemd/system ] || skip "PID 1 is not systemd"
U=hgt-rbu
UD=/usr/local/lib/systemd/system
UNITS="a b c d e f g h"
# Remove on exit only what the scenario made.
made_ud= made_parent=
[ -d $UD ] || made_ud=1
[ -d ${UD%/*} ] || made_parent=1
units_cleanup() {
    for x in $UNITS; do
        systemctl stop $U-$x.service > /dev/null 2>&1 || true
        systemctl disable $U-$x.service > /dev/null 2>&1 || true
        systemctl disable --runtime $U-$x.service > /dev/null 2>&1 || true
        systemctl unmask $U-$x.service > /dev/null 2>&1 || true
    done
    systemctl stop $U.target > /dev/null 2>&1 || true
    rm -f $UD/$U-*.service $UD/$U.target
    rm -rf /etc/systemd/system/$U-*.service.d /run/systemd/system/$U-*
    [ -z "$made_ud" ] || rmdir $UD 2> /dev/null || true
    [ -z "$made_parent" ] || rmdir ${UD%/*} 2> /dev/null || true
    systemctl daemon-reload || true
    systemctl reset-failed > /dev/null 2>&1 || true
    return 0
}
CLEANUP_HOOK=units_cleanup

# The units' state: active, enabled, and every link or file of theirs in
# the unit directories.
state() {
    for x in $UNITS; do
        [ "${1:-}" = "$x" ] && continue
        printf '%s %s %s\n' $x "$(systemctl is-active $U-$x.service)" "$(systemctl is-enabled $U-$x.service 2>&1)"
    done
    find /etc/systemd/system /run/systemd/system -name "$U*" -printf '%p %l\n' | sort
}
pidof_unit() { systemctl show -p MainPID --value "$1"; }

session() {
    hg -- bash -c "
        systemctl enable $U-a.service 2> /dev/null &&
        systemctl disable $U-b.service 2> /dev/null &&
        systemctl mask $U-c.service 2> /dev/null &&
        systemctl start $U-d.service &&
        systemctl stop $U-e.service &&
        systemctl enable --runtime $U-g.service 2> /dev/null &&
        systemctl start $U.target &&
        mkdir -p /etc/systemd/system/$U-h.service.d &&
        printf '[Service]\nEnvironment=HGT=1\n' > /etc/systemd/system/$U-h.service.d/override.conf &&
        mkdir -p /run/systemd/system/$U-d.service.d &&
        printf '[Service]\nEnvironment=HGT=2\n' > /run/systemd/system/$U-d.service.d/run.conf &&
        systemctl daemon-reload && systemctl restart $U-h.service" > "$S/session.out" 2>&1 ||
        { cat "$S/session.out"; die "session failed"; }
}

prepare() {
    units_cleanup
    mkdir -p $UD
    for x in $UNITS; do
        printf '[Unit]\nDescription=Hostgraph e2e %s\n[Service]\nExecStart=/bin/sleep infinity\n[Install]\nWantedBy=multi-user.target\n' $x > $UD/$U-$x.service
    done
    printf '[Unit]\nDescription=Hostgraph e2e target\nWants=%s-f.service\n' $U > $UD/$U.target
    systemctl daemon-reload
    systemctl enable $U-b.service 2> /dev/null
    systemctl start $U-e.service $U-h.service
    state > "$S/before"
}

expect() {
    grep -qxF -- "$1" "$S/rb.out" || { cat "$S/rb.out"; die "$2: no line: $1"; }
}

# 1. The binary.
prepare
H_PID=$(pidof_unit $U-h.service)
session
TX=$(basename "$(txdir)")
for f in systemd-before.txt systemd-after.txt; do [ -s "$(txdir)/$f" ] || die "no $f"; done
grep -q "^link /etc/systemd/system/multi-user.target.wants/$U-a.service	" "$(txdir)/systemd-after.txt" || die "systemd-after.txt has no link of a"
rb "$TX" --dry-run > "$S/dry.out" 2>&1 || { cat "$S/dry.out"; die "dry run failed"; }
grep -qxF "  units: stop $U-d.service (started by the session)" "$S/dry.out" || { cat "$S/dry.out"; die "dry run: no stop line"; }
grep -qxF "  units: disable $U-a.service (enabled by the session)" "$S/dry.out" || { cat "$S/dry.out"; die "dry run: no disable line"; }
rc=0
rb "$TX" > "$S/rb.out" 2>&1 || rc=$?
[ $rc = 0 ] || { cat "$S/rb.out"; die "rollback: exit $rc"; }
expect "units: stopped $U-d.service (started by the session)" binary
expect "units: disabled $U-a.service (enabled by the session)" binary
expect "units: disabled $U-g.service (enabled by the session)" binary
expect "units: enabled $U-b.service (disabled by the session)" binary
expect "units: unmasked $U-c.service (masked by the session)" binary
expect "units: started $U-e.service (active before the session)" binary
expect "units: restarted $U-h.service (its unit file or a drop-in changed)" binary
expect "units: $U-f.service: started during the session, not by the session (no daemon client of it named it)" binary
systemctl is-active --quiet $U-f.service || die "f was stopped (not the session's to stop)"
state f > "$S/after"
grep -v "^f " "$S/before" | diff - "$S/after" || die "binary: units not as before"
systemctl show -p Environment --value $U-h.service | grep -q HGT && die "h still has the session's drop-in"
[ "$(pidof_unit $U-h.service)" != "$H_PID" ] || die "h was not restarted"
[ ! -e /run/systemd/system/$U-d.service.d ] || die "the session's run-config drop-in is still there"
# The rollback transaction logs its systemctl calls and has its own snapshots.
RTX=$(ls -d "$STATE"/tx/* | LC_ALL=C sort | tail -n 1)
grep -q '"op":"exec","path":"[^"]*systemctl","argv":\["[^"]*systemctl","stop","'$U-d.service'"\]' "$RTX/events.jsonl" || die "the rollback did not log its stop"
[ -s "$RTX/systemd-before.txt" ] && [ -s "$RTX/systemd-after.txt" ] || die "the rollback transaction has no unit snapshots"
# Started by hand after the rollback: a rerun leaves it.
systemctl start $U-d.service
rc=0
rb "$TX" > "$S/rb.out" 2>&1 || rc=$?
[ $rc = 0 ] || { cat "$S/rb.out"; die "rerun: exit $rc"; }
grep -qF "units: $U-d.service: started after an earlier rollback of the session, left as it is" "$S/rb.out" || { cat "$S/rb.out"; die "rerun: no line for d"; }
systemctl is-active --quiet $U-d.service || die "rerun: d was stopped again"
systemctl stop $U-d.service

# 2. --no-units: listed, nothing done to units (the files go back).
prepare
session
TX=$(basename "$(txdir)")
rc=0
rb "$TX" --no-units > "$S/rb.out" 2>&1 || rc=$?
[ $rc = 0 ] || { cat "$S/rb.out"; die "--no-units: exit $rc"; }
expect "units: not done (--no-units): stop $U-d.service (started by the session)" --no-units
expect "units: not done (--no-units): enable $U-b.service (disabled by the session)" --no-units
systemctl is-active --quiet $U-d.service || die "--no-units stopped d"
systemctl is-enabled --quiet $U-a.service || die "--no-units disabled a"
[ ! -e /etc/systemd/system/$U-h.service.d ] || die "--no-units: the drop-in (a file) is still there"

# 3. rollback.sh: the same, without the binary's live plan.
prepare
H_PID=$(pidof_unit $U-h.service)
session
sh -n "$(txdir)/rollback.sh" || die "rollback.sh: syntax"
sh "$(txdir)/rollback.sh" --dry-run > "$S/dry.out" 2>&1 || { cat "$S/dry.out"; die "rollback.sh --dry-run failed"; }
grep -qxF "  units: stop $U-d.service (started by the session)" "$S/dry.out" || { cat "$S/dry.out"; die "rollback.sh dry run: no stop line"; }
rc=0
sh "$(txdir)/rollback.sh" > "$S/rb.out" 2>&1 || rc=$?
[ $rc = 0 ] || { cat "$S/rb.out"; die "rollback.sh: exit $rc"; }
expect "units: stopped $U-d.service (started by the session)" rollback.sh
expect "units: disabled $U-a.service (enabled by the session)" rollback.sh
expect "units: disabled $U-g.service (enabled by the session)" rollback.sh
expect "units: enabled $U-b.service (disabled by the session)" rollback.sh
expect "units: unmasked $U-c.service (masked by the session)" rollback.sh
expect "units: started $U-e.service (active before the session)" rollback.sh
expect "units: restarted $U-h.service (its unit file or a drop-in changed)" rollback.sh
expect "units: $U-f.service: started during the session, not by the session (no daemon client of it named it)" rollback.sh
state f > "$S/after"
grep -v "^f " "$S/before" | diff - "$S/after" || die "rollback.sh: units not as before"
[ "$(pidof_unit $U-h.service)" != "$H_PID" ] || die "rollback.sh: h was not restarted"
[ ! -e /run/systemd/system/$U-d.service.d ] || die "rollback.sh: the run-config drop-in is still there"
# A second run finds everything done.
rc=0
sh "$(txdir)/rollback.sh" > "$S/rb2.out" 2>&1 || rc=$?
[ $rc = 0 ] || { cat "$S/rb2.out"; die "rollback.sh again: exit $rc"; }
grep -q '^units: \(stopped\|started\|enabled\|disabled\|restarted\)' "$S/rb2.out" && { cat "$S/rb2.out"; die "rollback.sh again acted on units"; }
true

# 4. At boot (R1-R3; another boot, faked: the session's boot id in
# meta.json): the rollback is killed before its first action; `recover
# --boot`, the early part, puts the enablement back as link files (a
# disabled, b enabled, c unmasked; g's runtime link in /run is left: a
# reboot discards it) and calls nothing in systemd; it wants the one
# reboot (`--test-crash-at no-reboot`: not requested). After it (its marks moved
# to an earlier boot) the late part does no unit step. The reboot is not
# real: the enablement is compared (after a daemon-reload, /run's links
# dropped as a reboot drops them), not the active states.
enabled_state() {
    for x in $UNITS; do printf '%s %s\n' $x "$(systemctl is-enabled $U-$x.service 2>&1)"; done
    find /etc/systemd/system -name "$U*" -printf '%p %l\n' | sort
}
prepare
enabled_state > "$S/before-en"
session
TX=$(basename "$(txdir)")
python3 - "$STATE/tx/$TX/meta.json" <<'PY'
import json, sys
p = sys.argv[1]; m = json.load(open(p))
m['host']['boot_id'] = '00000000-0000-0000-0000-0000000000aa'
json.dump(m, open(p, 'w'))
PY
rc=0
rb "$TX" --test-crash-at before-units > "$S/rb.out" 2>&1 || rc=$?
[ $rc = 137 ] || { cat "$S/rb.out"; die "boot: rollback exit $rc, want the kill (137)"; }
RID=$(basename "$(grep -lx "rolls_back=$TX" /var/lib/hostgraph/pending/* | head -n 1)")
# The reboot emptied /run (g's runtime link, d's drop-in).
rm -rf /run/systemd/system/$U-* /run/systemd/system/*/$U-*
rc=0
"$HG_BIN" recover --boot --test-crash-at no-reboot > "$S/rb.out" 2>&1 || rc=$?
[ $rc = 0 ] || { cat "$S/rb.out"; die "boot: recover exit $rc"; }
expect "units: disabled $U-a.service as files (enabled by the session): 1 link removed, 0 made; the next boot applies them" boot
expect "units: enabled $U-b.service as files (disabled by the session): 0 links removed, 1 made; the next boot applies them" boot
expect "units: unmasked $U-c.service as files (masked by the session): 1 link removed, 0 made; the next boot applies them" boot
grep '^units: ' "$S/rb.out" | grep -v ' as files ' | grep -q '^units: \(stopped\|started\|restarted\|enabled\|disabled\|masked\|unmasked\|daemon-reload\)' && { cat "$S/rb.out"; die "boot: a unit call in the early part"; }
grep -q "test: the reboot is not requested" "$S/rb.out" || { cat "$S/rb.out"; die "boot: no reboot wanted"; }
B=$(cat /proc/sys/kernel/random/boot_id)
for f in early files_done stepped rebooted; do
    [ -f "$STATE/tx/$RID/$f" ] && sed -i "s/$B/00000000-0000-4000-8000-0000000000bb/g" "$STATE/tx/$RID/$f"
done
rc=0
"$HG_BIN" recover --late --test-crash-at no-reboot > "$S/rb-late.out" 2>&1 || rc=$?
[ $rc = 0 ] || { cat "$S/rb-late.out"; die "boot: recover --late exit $rc"; }
grep -q '^units: \(stopped\|started\|restarted\|enabled\|disabled\|daemon-reload\)' "$S/rb-late.out" && { cat "$S/rb-late.out"; die "boot: a unit call in the late part"; }
[ ! -e "/var/lib/hostgraph/pending/$RID" ] || die "boot: the marker is left"
systemctl daemon-reload
enabled_state > "$S/after-en"
diff "$S/before-en" "$S/after-en" || die "boot: the enablement is not as before"
true

# 5. Another boot (faked: the session's boot id in meta.json, S_BOOT in a
# copy of rollback.sh): no unit is started or stopped for its state, the
# enablement goes back and its unit follows it; the drop-in in /run counts
# as gone with the boot (left here, as /run was not really emptied).
for how in binary sh; do
    prepare
    session
    T=$(txdir)
    if [ $how = binary ]; then
        python3 - "$T/meta.json" <<'PY'
import json, sys
p = sys.argv[1]; m = json.load(open(p))
m['host']['boot_id'] = '00000000-0000-0000-0000-000000000000'
json.dump(m, open(p, 'w'))
PY
        rb "$(basename "$T")" --dry-run > "$S/dry.out" 2>&1 || { cat "$S/dry.out"; die "reboot: dry run failed"; }
        grep -qF "units: the host rebooted since the session" "$S/dry.out" || { cat "$S/dry.out"; die "reboot: no reboot line in the dry run"; }
        rc=0; rb "$(basename "$T")" > "$S/rb.out" 2>&1 || rc=$?
    else
        sed 's/^S_BOOT=.*/S_BOOT=00000000-0000-0000-0000-000000000000/' "$T/rollback.sh" > "$T/rollback-reboot.sh"
        rc=0; sh "$T/rollback-reboot.sh" > "$S/rb.out" 2>&1 || rc=$?
    fi
    [ $rc = 0 ] || { cat "$S/rb.out"; die "reboot $how: exit $rc"; }
    expect "units: disabled $U-a.service (enabled by the session)" "reboot $how"
    expect "units: enabled $U-b.service (disabled by the session)" "reboot $how"
    expect "units: started $U-b.service (its enablement went back)" "reboot $how"
    expect "units: unmasked $U-c.service (masked by the session)" "reboot $how"
    # h's drop-in in /etc went back: restarted; d's in /run did not.
    expect "units: restarted $U-h.service (its unit file or a drop-in changed)" "reboot $how"
    grep -q "^units: restarted $U-d" "$S/rb.out" && { cat "$S/rb.out"; die "reboot $how: d restarted for a drop-in in /run"; }
    grep -q "^units: \(stopped $U-d\|started $U-e\)" "$S/rb.out" && { cat "$S/rb.out"; die "reboot $how: acted on an active state"; }
    systemctl is-active --quiet $U-d.service || die "reboot $how: d was stopped"
    systemctl is-active --quiet $U-e.service && die "reboot $how: e was started"
    [ -e /run/systemd/system/$U-d.service.d/run.conf ] || die "reboot $how: the /run drop-in was removed"
    rm -f "$T/rollback-reboot.sh"
done

# 6. --to: units as at the checkpoint (systemd-cp-1.txt), then the rest;
# rollback.sh --to forwards --no-units to rollback-to-1.sh.
prepare
hg -- bash -c "systemctl start $U-d.service && $HG_BIN checkpoint one && systemctl enable $U-a.service 2> /dev/null && systemctl stop $U-e.service" > "$S/session.out" 2>&1 ||
    { cat "$S/session.out"; die "--to session failed"; }
T=$(txdir)
[ -f "$T/systemd-cp-1.txt" ] || die "--to: no checkpoint snapshot"
sh "$T/rollback.sh" --to 1 --no-units --dry-run > "$S/dry.out" 2>&1 || { cat "$S/dry.out"; die "--to: rollback.sh dry run failed"; }
grep -qxF "  units: disable $U-a.service (enabled by the session)" "$S/dry.out" || { cat "$S/dry.out"; die "--to: rollback-to-1.sh dry run has no disable"; }
grep -q "stop $U-d" "$S/dry.out" && { cat "$S/dry.out"; die "--to: d is stopped at checkpoint 1"; }
rc=0; rb "$(basename "$T")" --to 1 > "$S/rb.out" 2>&1 || rc=$?
[ $rc = 0 ] || { cat "$S/rb.out"; die "--to 1: exit $rc"; }
expect "units: disabled $U-a.service (enabled by the session)" "--to 1"
expect "units: started $U-e.service (active at the checkpoint)" "--to 1"
systemctl is-active --quiet $U-d.service || die "--to 1: d stopped"
rc=0; rb "$(basename "$T")" > "$S/rb.out" 2>&1 || rc=$?
[ $rc = 0 ] || { cat "$S/rb.out"; die "full after --to 1: exit $rc"; }
expect "units: stopped $U-d.service (started by the session)" "full after --to 1"
state f > "$S/after"
grep -v "^f " "$S/before" | diff - "$S/after" || die "full after --to 1: units not as before"
true

# 7. A unit that fails to start: reported, exit 4 (binary and rollback.sh).
# The session stops e; after it, a drop-in (not the session's) makes e's
# start fail (Type=exec: the start waits for the exec).
for how in binary sh; do
    prepare
    hg -- bash -c "systemctl stop $U-e.service" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "fail session failed"; }
    T=$(txdir)
    mkdir -p /etc/systemd/system/$U-e.service.d
    printf '[Service]\nType=exec\nExecStart=\nExecStart=/nonexistent/hgt-rbu\n' > /etc/systemd/system/$U-e.service.d/zz-broken.conf
    systemctl daemon-reload
    rc=0
    if [ $how = binary ]; then rb "$(basename "$T")" > "$S/rb.out" 2>&1 || rc=$?
    else sh "$T/rollback.sh" > "$S/rb.out" 2>&1 || rc=$?; fi
    [ $rc = 4 ] || { cat "$S/rb.out"; die "fail $how: exit $rc, want 4"; }
    grep -q "^units: start $U-e.service failed: " "$S/rb.out" || { cat "$S/rb.out"; die "fail $how: no failure line"; }
    rm -rf /etc/systemd/system/$U-e.service.d
    systemctl daemon-reload
    systemctl reset-failed $U-e.service > /dev/null 2>&1 || true
done
true
