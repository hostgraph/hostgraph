#!/usr/bin/env bash
# On a test machine, as root: one step of the rollback crash test (phase 2,
# steps 6 and 7). Driven by test/crash/rollback-crash.sh from
# the clone /home/dev/hostgraph on the driver server.
#
# With CRASH_TO=1 in the environment, every rollback below is a rollback
# --to 1 (the workload's checkpoint "mid"; rollback.sh --to 1 for
# `script`), compared with the state at the checkpoint; then a full
# rollback follows it (reference, and check after the binary finished the
# --to), compared with the reference's.
#
#   node.sh reference          workload session + uninterrupted rollback:
#                              timings, the reference fingerprint
#   node.sh arm MODE           workload session, then the rollback started
#                              in the background so that it crashes the
#                              machine (sysrq b, no sync):
#     POINT                    at failpoint POINT (after-wal, after-temp-write,
#                              after-rename, before-rb-done) of a random step
#                              that reaches it, or at after-end-times or
#                              before-pending-removal (once per rollback)
#     random                   after a random delay within the reference
#                              rollback's duration
#     pkg-POINT                as POINT, at a step on dpkg's database
#                              (/var/lib/dpkg/...: status, status-old, info/)
#     nobin-POINT              as POINT, run from a copy of the binary that
#                              is deleted (durably) once the pending marker
#                              exists: the boot unit must fall back to
#                              rollback.sh --pending (nobin-pkg-POINT too)
#     try-*                    (step 7) the workload session as a `try`
#                              (--checks none, --no-keepalive):
#       try-window[-random]    the machine crashes while it is armed, its
#                              root still open after its last write (a
#                              file that existed: its original is synced);
#                              -random: 0-5 s later. At boot: `expired`
#                              (by the boot), E case `boot`, the file back
#       try-pre-change         crashes once its armed marker is durable,
#                              before anything of the session (try
#                              --test-crash-at after-marker): nothing to
#                              roll back
#       try-rb-POINT           its deadline (30 s) comes; the watcher's
#                              rollback crashes at POINT (try
#                              --test-rollback-crash-at; a step from the
#                              reference's plan); try-nobin-rb-POINT: the
#                              binaries removed first (rollback.sh)
#       try-dec-confirmed      confirm --from-any crashes after its
#                              decision: the boot follows it, nothing is
#                              rolled back (then a person's rollback)
#       try-dec-expired        the watcher crashes after its decision
#       try-dec-requested      a person's rollback crashes after its
#                              decision, before its pending marker; the
#                              boot rolls back, the record says requested
#     boot-POINT               (step 7) the rollback crashes at
#                              before-units; at boot a boot part crashes
#                              once more: early-files (a plan step of the
#                              early part), early-reboot (before its
#                              reboot request), between (files_done
#                              written), late (a plan step of the late
#                              part); early-hang: the early part hangs at
#                              a step until its start timeout
#   node.sh script             after reference: the workload session again,
#                              rolled back by its rollback.sh (no binary):
#                              time, result against the reference
#   node.sh status             after arm, if the machine did not crash:
#                              whether the rollback ended without one
#   node.sh check MODE         after the reboot: recovery ran, nothing
#                              pending, fingerprint against the reference;
#                              one `result ...` line (ended_first=1: the
#                              random crash came after the rollback ended;
#                              with CRASH_TO, chained=ok|fail: the full
#                              rollback after it, also after a --to
#                              finished by rollback.sh)
#   node.sh cleanup            remove the workload, state and reference;
#                              point the boot unit at the real binary and
#                              copy it for the unit (nobin-* removes the copy)
#
# After the workload (and its checkpoint) the session also installs
# hostgraph-testpkg 1.0, upgrades it to 2.0, enables and starts its unit,
# and adds an nft table (inet hgcrash: one input chain, policy accept,
# dropping tcp port 9 only) and two routes in routing table 177 (no rule
# uses it): every rollback removes them again, dpkg's status files back
# exactly. After a reboot the network steps are skipped (the table and
# the routes went with the boot). A transient timer removes the test
# table and routes 10 minutes after each session, should a run stop
# halfway (a reboot removes them too).
#
# Without CRASH_TO: a unit enabled before the session, hgcrash-r.service
# (oneshot, writes $HGR from its drop-in to /run/hgcrash-r.state, ordered
# before the late boot unit), whose drop-in the session rewrites first:
# the plan puts it back last. After a crash its state must be the one
# before the session: nothing restarts it at boot (R3); the boot part that
# put the drop-in back (rollback.sh --pending in the late unit included)
# reboots (R2') and the unit starts from it (the result's rebooted
# and r_state); a person's rerun restarts it.
#
# Paths: the trees /var/tmp/hg-e2e/crash/tree and /etc/hostgraph-test/crash,
# state dir /var/tmp/hg-e2e/crash/state, reference data in
# /var/tmp/hg-crash-ref (all disk-backed).
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
E2E=$HERE/../e2e
HG=/root/hostgraph/zig-out/bin/hostgraph
W=/var/tmp/hg-e2e/crash
T1=$W/tree
T2=/etc/hostgraph-test/crash
STATE=$W/state
REF=/var/tmp/hg-crash-ref
NOBIN=/var/tmp/hg-crash-bin
RUNIT=hgcrash-r.service
RUNIT_FILE=/etc/systemd/system/$RUNIT
RUNIT_DROPIN=/etc/systemd/system/$RUNIT.d/v.conf
PENDING=/var/lib/hostgraph/pending
TO=${CRASH_TO:-}
case $TO in "" | 1) ;; *) echo "node.sh: CRASH_TO must be 1 or empty" >&2; exit 2 ;; esac
# CRASH_MAXCOPY=BYTES: the sessions run with --max-copy-size BYTES, and
# hostgraph-testpkg 1.0 is installed before them (the session upgrades
# it): below big.bin's 2 MiB, the package file comes from its kept .deb
# (check: the member was kept; the fingerprint hashes the package files).
MAXCOPY=()
[ -z "${CRASH_MAXCOPY:-}" ] || MAXCOPY=(--max-copy-size "$CRASH_MAXCOPY")
ARMED=/var/lib/hostgraph/armed
# A file the try-window session writes last (it existed before:
# workload.py setup).
LASTF=$T1/zz-last-write
TOARGS=()
[ -z "$TO" ] || TOARGS=(--to "$TO")
# The workload's list of directories without a `final` that the rollback
# touches (workload.py): no_final for a full rollback, no_final_to for --to.
NF=no_final
[ -z "$TO" ] || NF=no_final_to

die() { echo "node.sh: $*" >&2; exit 1; }
now() { date +%s.%N; }
secs() { python3 -c "import sys; print('%.2f' % (float(sys.argv[2]) - float(sys.argv[1])))" "$1" "$2"; }
fp() { python3 "$E2E/hgcheck.py" treefp "$T1"; echo "== $T2"; python3 "$E2E/hgcheck.py" treefp "$T2"; pkgfp; }
# The package the session installs (after the checkpoint): its state,
# dpkg's status files (put back exactly), its files, its user.
pkgfp() {
    echo "== packages"
    python3 - <<'PY'
import glob, hashlib, json, os, pwd, subprocess
def h(p):
    try:
        return hashlib.sha256(open(p, "rb").read()).hexdigest()
    except OSError as e:
        return "error %d" % e.errno
q = subprocess.run(["dpkg-query", "-W", "-f", "${db:Status-Abbrev}${Version}", "hostgraph-testpkg"], capture_output=True, text=True)
out = {
    "dpkg-query": q.stdout if q.returncode == 0 else "unknown",
    "audit": subprocess.run(["dpkg", "--audit"], capture_output=True, text=True).stdout,
    "status": h("/var/lib/dpkg/status"),
    "status-old": h("/var/lib/dpkg/status-old"),
    "files": sorted(p for g in ("/etc/hostgraph-testpkg*", "/usr/share/hostgraph-testpkg*", "/usr/lib/systemd/system/hostgraph-testpkg*",
                                "/etc/systemd/system/multi-user.target.wants/hostgraph-testpkg*", "/var/lib/dpkg/info/hostgraph-testpkg*")
                    for p in glob.glob(g)),
}
# Their contents too (big.bin from a kept .deb under CRASH_MAXCOPY).
out["contents"] = {p: h(p) for d in ("/etc/hostgraph-testpkg", "/usr/share/hostgraph-testpkg")
                   for p in sorted(glob.glob(d + "/**", recursive=True)) if os.path.isfile(p) and not os.path.islink(p)}
try:
    out["user"] = pwd.getpwnam("hostgraph-testpkg").pw_uid
except KeyError:
    out["user"] = None
# Its unit, and the test network objects (stdout and exit code only).
def run(*a):
    r = subprocess.run(list(a), capture_output=True, text=True)
    return [r.stdout, r.returncode]
out["unit-enabled"] = run("systemctl", "is-enabled", "hostgraph-testpkg.service")
out["unit-active"] = run("systemctl", "is-active", "hostgraph-testpkg.service")
out["nft-hgcrash"] = run("nft", "list", "table", "inet", "hgcrash")[1] == 0
out["r-enabled"] = run("systemctl", "is-enabled", "hgcrash-r.service")
out["r-active"] = run("systemctl", "is-active", "hgcrash-r.service")
try:
    out["r-state"] = open("/run/hgcrash-r.state").read()
except OSError:
    out["r-state"] = None
out["routes-177"] = run("ip", "-4", "route", "show", "table", "177")[0]
for k in sorted(out):
    print(k, json.dumps(out[k]))
PY
}
# The test package: no service left running, nothing installed (a run
# that failed may leave it; its purge rewrites the account files, as any
# deluser does).
pkg_reset() {
    systemctl stop hostgraph-testpkg.service > /dev/null 2>&1 || true
    if dpkg-query -W -f '${db:Status-Status}' hostgraph-testpkg 2> /dev/null | grep -q .; then
        dpkg --purge hostgraph-testpkg > /dev/null 2>&1 || true
    fi
    rm -f /var/mail/hostgraph-testpkg
    rm -f /var/cache/apt/archives/hostgraph-testpkg_1.0_all.deb
    # A rollback stopped after it put dpkg's status back but before the
    # package's files went leaves files dpkg no longer knows: remove them,
    # so the next iteration starts clean (the failed one is reported).
    if ! dpkg-query -W -f '${db:Status-Status}' hostgraph-testpkg 2> /dev/null | grep -q .; then
        rm -rf /etc/hostgraph-testpkg /usr/share/hostgraph-testpkg /var/lib/dpkg/info/hostgraph-testpkg.* \
            /usr/lib/systemd/system/hostgraph-testpkg.service \
            /etc/systemd/system/multi-user.target.wants/hostgraph-testpkg.service \
            /var/lib/systemd/deb-systemd-helper-enabled/hostgraph-testpkg.service.dsh-also \
            /var/lib/systemd/deb-systemd-helper-enabled/multi-user.target.wants/hostgraph-testpkg.service
        if getent passwd hostgraph-testpkg > /dev/null; then
            deluser --system --quiet hostgraph-testpkg > /dev/null 2>&1 || true
        fi
        if getent group hostgraph-testpkg > /dev/null; then
            delgroup --system --quiet hostgraph-testpkg > /dev/null 2>&1 || true
        fi
    fi
    systemctl daemon-reload
    systemctl reset-failed hostgraph-testpkg.service > /dev/null 2>&1 || true
    net_reset
}
# The restart unit: gone (before its setup, and at cleanup).
r_reset() {
    systemctl disable --now $RUNIT > /dev/null 2>&1 || true
    rm -rf "$RUNIT_FILE" "$RUNIT_FILE.d" /run/hgcrash-r.state
    systemctl daemon-reload
    systemctl reset-failed $RUNIT > /dev/null 2>&1 || true
}
# ... then set up as before the session: enabled, active, state "before".
r_setup() {
    r_reset
    mkdir -p "$RUNIT_FILE.d"
    printf '%s\n' '[Unit]' 'Description=Hostgraph crash test: a unit behind a restored drop-in' \
        'Before=hostgraph-recover-late.service' '[Service]' 'Type=oneshot' 'RemainAfterExit=yes' \
        'ExecStart=/bin/sh -c '"'"'echo "$HGR" > /run/hgcrash-r.state'"'" '[Install]' 'WantedBy=multi-user.target' > "$RUNIT_FILE"
    printf '%s\n' '[Service]' 'Environment=HGR=before' > "$RUNIT_DROPIN"
    systemctl daemon-reload
    systemctl enable --now $RUNIT > /dev/null 2>&1 || die "$RUNIT did not start"
    [ "$(cat /run/hgcrash-r.state)" = before ] || die "$RUNIT: state not \"before\""
}
# The test network objects (test table and routing table only).
net_reset() {
    nft delete table inet hgcrash > /dev/null 2>&1 || true
    ip -4 route flush table 177 > /dev/null 2>&1 || true
}
NETHEAL=hg-crash-netheal
# The persistent safety net (test/e2e/bootheal.sh): the workload's firewall
# (inet hgcrash, an input hook on every interface) is kernel state only, so
# a reboot clears it; the net also puts /etc/ufw back at the next boot,
# before ufw.service, should anything have enabled it. Re-armed by every
# iteration (it removes itself at boot).
HEALDIR=/var/tmp/hg-crash-heal
boot_heal_arm() {
    rm -rf "$HEALDIR"
    [ -d /etc/ufw ] || return 0
    mkdir -p "$HEALDIR"
    cp -a /etc/ufw "$HEALDIR/etc-ufw"
    sh "$E2E/bootheal.sh" install crash "$HEALDIR" > /dev/null
}
net_heal_arm() {
    systemctl stop "$NETHEAL.timer" "$NETHEAL.service" > /dev/null 2>&1 || true
    systemctl reset-failed "$NETHEAL.service" > /dev/null 2>&1 || true
    systemd-run --quiet --unit "$NETHEAL" --on-active=10min /bin/sh -c \
        'nft delete table inet hgcrash; ip -4 route flush table 177' > /dev/null
}
# fpcmp A B NO_FINAL: compare fingerprints A and B. Paths in the JSON
# list NO_FINAL (absolute; workload.py: directories the session has no
# `final` for, whose times the rollback keeps) may differ in mtime only.
# Prints "<exempt> <other>": exempt mtime-only differences on those
# directories, every other difference (directory mtimes elsewhere too).
# Each other difference goes to $W/fpdiff (path, then A's and B's entry).
fpcmp() {
    python3 - "$1" "$2" "$3" "$T1" "$T2" "$W/fpdiff" <<'EOF'
import json, sys
def load(p):
    out, sect = {}, ""
    for line in open(p):
        if line.startswith("== "):
            sect = line[3:].strip()
            continue
        k, v = line.rstrip("\n").split(" ", 1)
        out[(sect, k)] = json.loads(v)
    return out
a, b = load(sys.argv[1]), load(sys.argv[2])
t1, t2 = sys.argv[4], sys.argv[5]
exempt_keys = set()
for path in json.load(open(sys.argv[3])):
    for sect, root in (("", t1), (t2, t2)):
        if path.startswith(root + "/"):
            exempt_keys.add((sect, path[len(root) + 1:]))
exempt = other = 0
diffs = open(sys.argv[6], "a")
for k in sorted(set(a) | set(b)):
    x, y = a.get(k), b.get(k)
    if x == y:
        continue
    if k in exempt_keys and x and y and x.get("type") == y.get("type") == 0o040000:
        x2, y2 = dict(x), dict(y)
        x2.pop("mtime_ns", None); y2.pop("mtime_ns", None)
        if x2 == y2:
            exempt += 1
            continue
    other += 1
    diffs.write("%s %s\n  %s\n  %s\n" % (sys.argv[1].rsplit("/", 1)[-1] + " vs " + sys.argv[2].rsplit("/", 1)[-1], "/".join(p for p in k if p), json.dumps(x, sort_keys=True), json.dumps(y, sort_keys=True)))
print(exempt, other)
EOF
}

# A list of the workload's directories without a `final` (its session's
# output) as a JSON file: no_final FILE [KEY] (KEY: no_final, no_final_to).
no_final() { sed -n "s/^${2:-$NF} //p" "$W/session.out" > "$1"; [ -s "$1" ] || die "the workload printed no ${2:-$NF} list"; }
# The state a rollback of this run must leave, as a fingerprint file: the
# reference's; with CRASH_TO, the state at this run's checkpoint (as its
# session printed it): files written before the checkpoint carry this
# run's times, so no other run's state compares.
expected() {
    if [ -n "$TO" ]; then
        sed -n 's/^cpfp //p' "$W/session.out" > "$W/checkpoint.fp"
        [ -s "$W/checkpoint.fp" ] || die "the workload printed no checkpoint fingerprint"
        # Packages at the checkpoint: as before the session.
        sed -n '/^== packages$/,$p' "$REF/before.fp" >> "$W/checkpoint.fp"
        echo "$W/checkpoint.fp"
    else
        echo "$REF/reference.fp"
    fi
}
# Both lists together: the directories whose times a full rollback after a
# --to leaves at a rollback's run time.
no_final_both() {
    python3 -c "import json,sys; print(json.dumps(sorted(set(json.load(open(sys.argv[1]))) | set(json.load(open(sys.argv[2]))))))" "$2" "$3" > "$1"
}

newest_tx() { ls -d "$STATE"/tx/* 2>/dev/null | LC_ALL=C sort | tail -n 1 | xargs -r basename; }
# The newest rollback of transaction $1 (meta.json kind and rolls_back:
# the newest such transaction).
rb_tx() {
    python3 - "$STATE/tx" "$1" <<'PY' || true
import json, os, sys
d, tx = sys.argv[1], sys.argv[2]
for x in sorted(os.listdir(d), reverse=True):
    try:
        m = json.load(open(os.path.join(d, x, "meta.json")))
    except Exception:
        continue
    if m.get("kind") == "rollback" and m.get("rolls_back") == tx:
        print(x)
        break
PY
}
our_markers() { grep -ls "^state_dir=$STATE\$" "$PENDING"/* 2>/dev/null || true; }
# Armed markers of our `try`s (their watchers stopped, removed: prepare
# and cleanup).
our_armed() { grep -ls "^state_dir=$STATE\$" "$ARMED"/* 2>/dev/null || true; }
disarm_ours() {
    local m u
    for m in $(our_armed); do
        u=$(sed -n 's/^unit=//p' "$m")
        [ -z "$u" ] || systemctl stop "$u" > /dev/null 2>&1 || true
        rm -f "$m"
    done
}
# The session transaction of this iteration (not a rollback).
session_tx() {
    python3 - "$STATE/tx" <<'PY' || true
import json, os, sys
d = sys.argv[1]
for x in sorted(os.listdir(d) if os.path.isdir(d) else [], reverse=True):
    try:
        m = json.load(open(os.path.join(d, x, "meta.json")))
    except Exception:
        continue
    if m.get("kind") != "rollback":
        print(x)
        break
PY
}

# The workload's tree and its session; TX in $W/tx. The tree is synced before
# the session, and this test's own files after it (own_sync); what the session
# wrote is not: that it is on disk when its end is recorded is hostgraph's
# work (docs/rollback.md -> On disk first). SESS: trace, or a `try` (with
# TRY_ARGS): try (in the foreground, to its session's end), try-open (in
# the background, the session left open after the root's exit), try-bg
# (in the background, 2 s later; nothing waited for).
SESS=trace
TRY_ARGS=()
prepare() {
    [ "$(stat -f -c %T /var/tmp)" != tmpfs ] || die "/var/tmp is tmpfs"
    for m in $(our_markers); do rm -f "$m"; done
    disarm_ours
    [ ! -e "$T1" ] || chattr -R -i -a "$T1" 2>/dev/null || true
    [ ! -e "$T2" ] || chattr -R -i -a "$T2" 2>/dev/null || true
    rm -rf "$W" "$T2"
    mkdir -p "$W" "$REF" "$(dirname "$T2")"
    pkg_reset
    "$E2E/pkg/build.sh" "$W/pkg" > "$W/pkg-build.log" 2>&1 || { cat "$W/pkg-build.log"; die "building hostgraph-testpkg failed"; }
    python3 "$HERE/workload.py" setup "$T1" "$T2"
    # CRASH_MAXCOPY: 1.0 is installed before the session (its unit
    # disabled, as a first install leaves it), its .deb in apt's archives;
    # the session upgrades it, so big.bin (2 MiB) over the max copy size is
    # not saved and goes back from the 1.0 .deb kept at the session's end
    # (D24). Without it the session installs both versions: nothing to
    # take from a .deb.
    local pre=$W/pkg/hostgraph-testpkg_1.0_all.deb
    if [ ${#MAXCOPY[@]} -gt 0 ]; then
        dpkg -i "$pre" > "$W/pre-install.log" 2>&1 < /dev/null || { cat "$W/pre-install.log"; die "installing hostgraph-testpkg 1.0 before the session failed"; }
        cp "$pre" /var/cache/apt/archives/
        pre=""
    fi
    local dropin=""
    if [ -z "$TO" ]; then r_setup; dropin=$RUNIT_DROPIN; else r_reset; fi
    fp > "$REF/before.fp"
    printf '%s\n' 'table inet hgcrash {' \
        '    chain input { type filter hook input priority 10; policy accept; tcp dport 9 counter drop; }' '}' > "$W/hgcrash.nft"
    sync
    net_heal_arm
    boot_heal_arm
    local t0 t1
    t0=$(now)
    # The workload, then (after its checkpoint) the package, its unit and
    # the test network objects. try-open: then a leftover (sleep, its exec
    # seen before the next line), a last write to a file that existed (a
    # builtin: no exec after it), and the root exits: the exit clock runs,
    # the session stays open (no `final` events).
    local script='{ [ -z "$7" ] || printf "%s\n" "[Service]" "Environment=HGR=session" > "$7"; } &&
         python3 "$1" mutate "$2" "$3" &&
         { [ -z "$4" ] || dpkg -i "$4" > /dev/null 2>&1 < /dev/null; } && dpkg -i "$5" > /dev/null 2>&1 < /dev/null &&
         systemctl enable --now hostgraph-testpkg.service > /dev/null 2>&1 &&
         nft -f "$6" && ip -4 route add blackhole 198.51.100.0/24 table 177 &&
         ip -4 route add 203.0.113.0/24 dev lo table 177'
    local sargs=(sh "$HERE/workload.py" "$T1" "$T2" "$pre" "$W/pkg/hostgraph-testpkg_2.0_all.deb" "$W/hgcrash.nft" "$dropin")
    local try=("${TRY_BIN:-$HG}" try --state-dir "$STATE" "${MAXCOPY[@]}" --checks none --no-keepalive "${TRY_ARGS[@]}")
    export CRASH_HG=$HG CRASH_HGCHECK=$E2E/hgcheck.py
    case $SESS in
    trace)
        "$HG" trace --state-dir "$STATE" "${MAXCOPY[@]}" -- bash -c "$script" "${sargs[@]}" > "$W/session.out" 2>&1 ||
            { tail -n 30 "$W/session.out"; die "session failed"; } ;;
    try)
        # Returns at the session's end; the clock runs from the root's exit.
        "${try[@]}" -- bash -c "$script" "${sargs[@]}" > "$W/session.out" 2>&1 < /dev/null ||
            { tail -n 30 "$W/session.out"; die "try session failed"; } ;;
    try-open)
        script="$script"' && { sleep 900 & until read -r c < /proc/$!/comm && [ "$c" = sleep ]; do :; done; printf "last\n" > "$8"; }'
        setsid "${try[@]}" -- bash -c "$script" "${sargs[@]}" "$LASTF" > "$W/session.out" 2>&1 < /dev/null &
        local i tx
        for i in $(seq 1200); do
            tx=$(newest_tx || true)
            [ -n "$tx" ] && grep -q '"type":"clock".*"source":"exit"' "$STATE/tx/$tx/try.jsonl" 2> /dev/null && break
            sleep 0.5
        done
        grep -qx last "$LASTF" || { tail -n 30 "$W/session.out"; die "the try session did not make its last write"; }
        grep -q '"type":"clock".*"source":"exit"' "$STATE/tx/$tx/try.jsonl" || { tail -n 30 "$W/session.out"; die "no exit clock"; } ;;
    try-bg)
        # Started 2 s later, after this ssh session ended (try-pre-change
        # crashes the machine at once).
        setsid bash -c 'sleep 2; exec "$@"' try "${try[@]}" -- bash -c "$script" "${sargs[@]}" > "$W/session.out" 2>&1 < /dev/null &
        return 0 ;;
    esac
    t1=$(now)
    secs "$t0" "$t1" > "$W/session_s"
    newest_tx > "$W/tx"
    case $SESS in
    trace)
        "$HG" rollback --state-dir "$STATE" "$(cat "$W/tx")" "${TOARGS[@]}" --dry-run --json > "$W/plan.json" ||
            die "dry run failed" ;;
    try)
        # The plan the deadline's rollback makes (a dry run only reads the
        # decision), and the state the session left.
        "$HG" rollback --state-dir "$STATE" "$(cat "$W/tx")" --unattended expired --dry-run --json > "$W/plan.json" ||
            die "dry run failed"
        fp > "$W/session.fp" ;;
    esac
    own_sync
}

# fsync the test's own files, one by one (uutils' `sync FILE` syncs everything).
own_sync() {
    find "$W" "$REF" \( -path "$T1" -o -path "$STATE" \) -prune -o \( -type f -o -type d \) -print0 |
        python3 -c 'import os, sys
for f in sys.stdin.buffer.read().split(b"\0")[:-1]:
    d = os.open(f, os.O_RDONLY); os.fsync(d); os.close(d)'
}

cmd_reference() {
    prepare
    local tx t0 t1 base="before the session"
    tx=$(cat "$W/tx")
    [ -z "$TO" ] || base="at the checkpoint"
    t0=$(now)
    "$HG" rollback --state-dir "$STATE" "$tx" "${TOARGS[@]}" > "$W/rb.out" 2>&1 || { tail -n 30 "$W/rb.out"; die "reference rollback failed"; }
    t1=$(now)
    secs "$t0" "$t1" > "$REF/rollback_s"
    fp > "$REF/reference.fp"
    cp "$W/plan.json" "$REF/plan.json"
    # The state before this session: each iteration's start is compared
    # with it (an earlier iteration's leftovers fail the next one too).
    cp "$REF/before.fp" "$REF/clean.fp"
    cp "$W/session_s" "$REF/session_s"
    no_final "$REF/no_final.json"
    # The reference differs from the state before the session (with
    # CRASH_TO: at the checkpoint) exactly in the mtimes of the
    # directories without a `final`, nowhere else.
    local exempt other
    local want_fp=$REF/before.fp
    [ -z "$TO" ] || want_fp=$(expected)
    read -r exempt other < <(fpcmp "$want_fp" "$REF/reference.fp" "$REF/no_final.json")
    local want
    want=$(python3 -c "import json,sys; print(len(json.load(open(sys.argv[1]))))" "$REF/no_final.json")
    [ "$other" = 0 ] || die "reference: $other differences from the state $base other than the expected directory mtimes"
    [ "$exempt" = "$want" ] || die "reference: $exempt of the $want directories without a final differ (the times of the others were restored: rule wrong?)"
    local chained=""
    if [ -n "$TO" ]; then
        # Then a full rollback: back to the state before the session, the
        # directories without a `final` in either rollback aside.
        "$HG" rollback --state-dir "$STATE" "$tx" > "$W/full.out" 2>&1 || { tail -n 30 "$W/full.out"; die "reference full rollback after --to failed"; }
        fp > "$W/full.fp"
        no_final "$W/nf_full.json" no_final
        no_final_both "$W/nf_both.json" "$W/nf_full.json" "$REF/no_final.json"
        local e2 o2
        read -r e2 o2 < <(fpcmp "$REF/before.fp" "$W/full.fp" "$W/nf_both.json")
        [ "$o2" = 0 ] || die "reference: the full rollback after --to: $o2 differences from the state before the session other than the expected directory mtimes"
        chained=" chained_no_final_mtimes=$e2"
    fi
    local steps last
    steps=$(steps_of any | wc -l)
    last=$(tail -n 1 "$W/session.out")
    local tw=""
    if [ -z "$TO" ]; then
        # try-window's reference (step 7): the same session as a `try`,
        # left open after the root's exit, rolled back uncrashed by a
        # person (`requested`: the deadline's policy; its leftover
        # stopped, E the stop). The session has no `final` events.
        SESS=try-open TRY_ARGS=(--confirm 30m)
        prepare
        local ttx
        ttx=$(cat "$W/tx")
        "$HG" rollback --state-dir "$STATE" "$ttx" > "$W/rb-try.out" 2>&1 || { tail -n 30 "$W/rb-try.out"; die "try-window reference rollback failed"; }
        [ ! -e "$ARMED/$ttx" ] || die "try-window reference: still armed"
        fp > "$REF/try-window.fp"
        local te to_
        read -r te to_ < <(fpcmp "$REF/before.fp" "$REF/try-window.fp" "$REF/no_final.json")
        cp "$W/fpdiff" "$REF/try-window.fpdiff" 2> /dev/null || true
        tw=" try_window_vs_before=$te,$to_"
        SESS=trace
    fi
    echo "reference kernel=$(uname -r) to=${TO:-full} session_s=$(cat "$REF/session_s") rollback_s=$(cat "$REF/rollback_s") steps=$steps no_final=$want$chained$tw $last"
}

# Plan steps (indices) that reach failpoint $1: of a kind that does, and
# (but for `any`) found to do by the dry run. A step already done (e.g. the
# workload's removexattr of an xattr a file never had: logged, failed)
# acts on nothing, and the failpoints after the action never fire for it.
# $2 = pkg: only steps on dpkg's database.
steps_of() {
    python3 - "${PLAN_JSON:-$W/plan.json}" "$1" "${2:-}" <<'EOF'
import json, sys
plan = json.load(open(sys.argv[1]))
point = sys.argv[2]
pkg = sys.argv[3] == "pkg"
def on_db(s):
    return any((p or "").startswith("/var/lib/dpkg/") for p in (s["path"], s.get("from")))
kinds = {
    "after-wal": {"restore", "recreate", "replace", "move", "exchange", "remove", "unlink", "times"},
    "after-temp-write": {"recreate", "replace"},
    "after-rename": {"recreate", "replace", "move", "exchange", "times"},
    "before-rb-done": {"restore", "recreate", "replace", "move", "exchange", "remove", "unlink", "unflag", "flag", "times"},
}.get(point)
for i, s in enumerate(plan["steps"]):
    if pkg and not on_db(s):
        continue
    if kinds is None or (s["kind"] in kinds and s.get("status") == "todo"):
        print(i)
EOF
}

cmd_arm() {
    local mode=$1 point bin=$HG n="" at only=""
    echo "$mode" > /var/tmp/hg-crash-mode.tmp
    case $mode in
    try-* | boot-*)
        [ -z "$TO" ] || die "$mode runs without CRASH_TO"
        cmd_arm7 "$mode"
        return ;;
    esac
    prepare
    local tx
    tx=$(cat "$W/tx")
    case $mode in
    nobin-*) point=${mode#nobin-} ;;
    *) point=$mode ;;
    esac
    case $point in pkg-*) point=${point#pkg-} only=pkg ;; esac
    if [ "$point" = random ]; then
        at=""
    elif case $point in before-pending-removal | after-end-times | before-units | before-net | after-net-action | before-sysctl) true ;; *) false ;; esac; then
        # Once per rollback, not per step.
        at=$point
    else
        local cand
        cand=$(steps_of "$point" $only)
        [ -n "$cand" ] || die "no step${only:+ on the package database} reaches $point"
        if [ "${mode#nobin-}" != "$mode" ]; then
            if [ -z "$TO" ]; then
                # Before the step that puts the restart unit's drop-in
                # back, so rollback.sh in the late unit does it (and the
                # restart).
                local r_at
                r_at=$(python3 -c 'import json,sys; print(min(i for i, s in enumerate(json.load(open(sys.argv[1]))["steps"]) if s["path"] == sys.argv[2]))' "$W/plan.json" "$RUNIT_DROPIN") ||
                    die "no plan step puts $RUNIT_DROPIN back"
                cand=$(printf '%s\n' "$cand" | awk -v r="$r_at" '$1 < r')
            fi
            if [ -z "$only" ]; then
                # Late enough that the binary is gone before the crash.
                local late
                late=$(printf '%s\n' "$cand" | awk -v m="$(steps_of any | wc -l)" '$1 >= m / 2')
                [ -z "$late" ] || cand=$late
            fi
            [ -n "$cand" ] || die "no step before the restart unit's drop-in reaches $point"
        fi
        n=$(printf '%s\n' "$cand" | shuf -n 1)
        at=$point:$n
    fi
    if [ "${mode#nobin-}" != "$mode" ]; then
        rm -rf "$NOBIN"
        mkdir -p "$NOBIN"
        cp "$HG" "$NOBIN/hostgraph"
        bin=$NOBIN/hostgraph
    fi
    rm -f "$W/dirty_start"
    if [ -f "$REF/clean.fp" ]; then
        local de do_
        echo '[]' > "$W/none.json"
        read -r de do_ < <(fpcmp "$REF/clean.fp" "$REF/before.fp" "$W/none.json")
        if [ "$do_" != 0 ]; then
            echo "$do_" > "$W/dirty_start"
            cp "$W/fpdiff" "$W/dirty.fpdiff"
        fi
    fi
    # The step's kind and how many steps follow it of each kind (a crash
    # followed only by `times` steps leaves a clean boot, R2': times alone
    # are no change, so 0 rollback reboots, not 1). Before the launch: an
    # early failpoint can crash the machine before anything after it.
    local about=""
    if [ -n "$n" ]; then
        about=$(python3 -c '
import collections, json, sys
st = json.load(open(sys.argv[1]))["steps"]
n = int(sys.argv[2])
rest = collections.Counter(s["kind"] for s in st[n + 1:])
print("step_kind=%s of=%d after=%s" % (st[n]["kind"], len(st), ",".join("%s:%d" % kv for kv in sorted(rest.items())) or "-"))
' "$W/plan.json" "$n")
    fi
    local args=(rollback --state-dir "$STATE" "$tx" "${TOARGS[@]}")
    [ -z "$at" ] || args+=(--test-crash-at "$at" --test-crash-mode sysrq)
    # Package steps come early in the plan: the failpoint waits until the
    # binary is gone.
    [ "${mode#nobin-}" = "$mode" ] || [ -z "$only" ] || args+=(--test-crash-wait "$W/nobin.removed")
    rm -f "$W/rb.exit" "$W/nobin.removed"
    # Detached from this ssh session; the exit code lands in rb.exit if the
    # machine does not crash.
    setsid bash -c '"$@" > '"$W"'/rb.out 2>&1; echo $? > '"$W"'/rb.exit' rb "$bin" "${args[@]}" < /dev/null > /dev/null 2>&1 &
    if [ "${mode#nobin-}" != "$mode" ]; then
        # The marker exists before the first action; then the binary goes,
        # durably (sysrq does not sync).
        local i
        for i in $(seq 4000); do
            [ -z "$(our_markers)" ] || break
            [ ! -e "$W/rb.exit" ] || break
            sleep 0.005
        done
        [ -n "$(our_markers)" ] || die "no pending marker appeared"
        # The boot unit's own copy goes too (phase 3 step 2): it would
        # finish the rollback instead of rollback.sh. Cleanup puts it back.
        rm -f "$NOBIN/hostgraph" /var/lib/hostgraph/bin/hostgraph
        sync "$NOBIN" /var/lib/hostgraph/bin
        [ -e "$W/rb.exit" ] && die "the rollback ended before the binary was removed"
        echo removed > "$W/nobin.removed"
        sync "$W/nobin.removed"
    fi
    if [ "$point" = random ]; then
        local d
        d=$(python3 -c "import random,sys; print('%.3f' % (random.random() * float(sys.argv[1])))" "$(cat "$REF/rollback_s")")
        setsid bash -c "sleep $d; echo b > /proc/sysrq-trigger" < /dev/null > /dev/null 2>&1 &
        echo "armed mode=$mode delay=$d"
    elif [ -n "$n" ]; then
        echo "armed mode=$mode at=$at $about"
    else
        echo "armed mode=$mode at=$at"
    fi
}

# A plan step (1-based for the boot failpoints: n + 1) of failpoint
# POINT's kinds, at random; die if none.
pick_step() {
    local cand
    cand=$(steps_of "$1")
    [ -n "$cand" ] || die "no step reaches $1"
    printf '%s\n' "$cand" | shuf -n 1
}

# Step 7's modes (node.sh's header). Every crash comes from a process
# started in the background (setsid), so this ssh session ends first.
cmd_arm7() {
    local mode=$1 tx at="" n="" d
    case $mode in
    try-window | try-window-random)
        SESS=try-open TRY_ARGS=(--confirm 30m)
        prepare
        if [ $mode = try-window ]; then d=1; else d=$(python3 -c 'import random; print("%.3f" % random.uniform(1, 10))'); fi
        setsid bash -c "sleep $d; echo b > /proc/sysrq-trigger" < /dev/null > /dev/null 2>&1 &
        echo "armed mode=$mode delay=$d" ;;
    try-pre-change)
        SESS=try-bg TRY_ARGS=(--confirm 30m --test-crash-at after-marker --test-crash-mode sysrq)
        prepare
        echo "armed mode=$mode" ;;
    try-rb-* | try-nobin-rb-*)
        local point=${mode#try-rb-}
        point=${point#try-nobin-rb-}
        case $point in
        before-units | before-pending-removal) at=$point ;;
        *) n=$(PLAN_JSON=$REF/plan.json pick_step "$point"); at=$point:$n ;;
        esac
        # The deadline after the session's end: time for the dry run.
        TRY_ARGS=(--confirm 90s --test-rollback-crash-at "$at")
        if [ "${mode#try-nobin-}" != "$mode" ]; then
            TRY_ARGS+=(--test-rollback-crash-wait "$W/nobin.removed")
            # Run from a copy, as nobin-*: the watcher's rollback runs it
            # and installs the boot unit with it as the fallback, which
            # goes with the boot unit's copy.
            rm -rf "$NOBIN"
            mkdir -p "$NOBIN"
            cp "$HG" "$NOBIN/hostgraph"
            TRY_BIN=$NOBIN/hostgraph
        fi
        SESS=try
        # The reference's plan picks the step (the try's marker names it
        # before its session runs); the try's own plan must agree.
        prepare
        if [ -n "$n" ]; then
            python3 - "$REF/plan.json" "$W/plan.json" "$n" <<'PY' || die "the try's plan differs from the reference's at step $n"
import json, sys
a, b, n = json.load(open(sys.argv[1]))["steps"], json.load(open(sys.argv[2]))["steps"], int(sys.argv[3])
k = lambda s: (s["kind"], s["path"], s.get("status"))
sys.exit(0 if len(a) == len(b) and k(a[n]) == k(b[n]) else 1)
PY
        fi
        if [ "${mode#try-nobin-}" != "$mode" ]; then
            # Once the watcher's rollback has its pending marker, the
            # boot unit's copy goes, durably: the late unit's rollback.sh
            # --pending finishes it (option (a), docs/try.md -> Limits).
            setsid bash -c '
                for i in $(seq 2400); do grep -ls "^state_dir=$1\$" '"$PENDING"'/* > /dev/null 2>&1 && break; sleep 0.05; done
                rm -f /var/lib/hostgraph/bin/hostgraph "$3/hostgraph"; sync /var/lib/hostgraph/bin "$3"
                echo removed > "$2"; sync "$2"' nobin "$STATE" "$W/nobin.removed" "$NOBIN" < /dev/null > /dev/null 2>&1 &
        fi
        echo "armed mode=$mode at=$at" ;;
    try-dec-confirmed)
        SESS=try TRY_ARGS=(--confirm 5m)
        prepare
        tx=$(cat "$W/tx")
        setsid bash -c 'sleep 2; exec "$@"' c "$HG" confirm --state-dir "$STATE" --from-any --test-crash-at after-decision --test-crash-mode sysrq "$tx" > "$W/confirm.out" 2>&1 < /dev/null &
        echo "armed mode=$mode" ;;
    try-dec-expired)
        SESS=try TRY_ARGS=(--confirm 30s --test-crash-at watcher-after-decision --test-crash-mode sysrq)
        prepare
        echo "armed mode=$mode" ;;
    try-dec-requested)
        SESS=try TRY_ARGS=(--confirm 5m)
        prepare
        tx=$(cat "$W/tx")
        setsid bash -c 'sleep 2; exec "$@"' r "$HG" rollback --state-dir "$STATE" "$tx" --test-crash-at after-decision --test-crash-mode sysrq > "$W/rb.out" 2>&1 < /dev/null &
        echo "armed mode=$mode" ;;
    boot-*)
        # A person's rollback crashes at before-units (its marker and
        # meta.json durable, nothing acted on); at boot a boot part
        # crashes once more at POINT (or the early part hangs).
        local bp
        prepare
        tx=$(cat "$W/tx")
        case ${mode#boot-} in
        early-files) bp=boot-crash:early-files:$(( $(pick_step after-wal) + 1 )) ;;
        early-reboot) bp=boot-crash:early-reboot ;;
        between) bp=boot-crash:between ;;
        late) bp=boot-crash:late:$(( $(pick_step any) + 1 )) ;;
        early-hang) bp=early-hang:$(( $(pick_step after-wal) + 1 )) ;;
        *) die "unknown mode $mode" ;;
        esac
        rm -f "$W/rb.exit"
        setsid bash -c '"$@" > '"$W"'/rb.out 2>&1; echo $? > '"$W"'/rb.exit' rb "$HG" rollback --state-dir "$STATE" "$tx" \
            --test-crash-at before-units --test-crash-mode sysrq --test-crash-at "$bp" < /dev/null > /dev/null 2>&1 &
        echo "armed mode=$mode at=$bp" ;;
    *) die "unknown mode $mode" ;;
    esac
    date +%s > "$W/armed_at"
}

cmd_script() {
    [ -f "$REF/reference.fp" ] || die "no reference: run node.sh reference first"
    prepare
    local tx t0 t1 rc=0
    tx=$(cat "$W/tx")
    t0=$(now)
    sh "$STATE/tx/$tx/rollback.sh" "${TOARGS[@]}" > "$W/sh.out" 2>&1 || rc=$?
    t1=$(now)
    fp > "$W/after.fp"
    local exempt other
    read -r exempt other < <(fpcmp "$(expected)" "$W/after.fp" "$REF/no_final.json")
    echo "script kernel=$(uname -r) to=${TO:-full} rollback_sh_s=$(secs "$t0" "$t1") exit=$rc steps=$(steps_of any | wc -l) no_final_mtimes=$exempt other_diffs=$other"
}

cmd_status() {
    local m tx
    m=$(cat /var/tmp/hg-crash-mode.tmp 2> /dev/null || true)
    case $m in
    try-*)
        # No crash: the try ended (rolled back or confirmed), or 10 min
        # passed since it was armed.
        tx=$(session_tx)
        if [ -n "$tx" ] && grep -qE '"type":"(rolled_back|confirmed)"' "$STATE/tx/$tx/try.jsonl" 2> /dev/null; then
            echo "ended try: $(grep -oE '"type":"(rolled_back|confirmed)"' "$STATE/tx/$tx/try.jsonl" | tail -n 1)"
        elif [ -f "$W/armed_at" ] && [ $(( $(date +%s) - $(cat "$W/armed_at") )) -gt 600 ]; then
            echo "ended: no crash 10 min after arm"
        else
            echo running
        fi
        return ;;
    esac
    if [ -e "$W/rb.exit" ]; then
        echo "ended exit=$(cat "$W/rb.exit")"
        tail -n 5 "$W/rb.out"
    else
        echo running
    fi
}

rb_status() {
    [ -f "$STATE/tx/$1/meta.json" ] || return 0
    python3 -c "import json,sys; print(json.load(open(sys.argv[1])).get('status'))" "$STATE/tx/$1/meta.json"
}

cmd_check() {
    local mode=$1 tx rid st reasons="" rerun=0 unit_ran=no by=binary ended_first=0
    tx=$(cat "$W/tx" 2> /dev/null || true)
    [ -n "$tx" ] || tx=$(session_tx)
    rid=$(rb_tx "$tx")
    # The boot units: the early part before sysinit.target, the late part
    # (rollback.sh without the binary, the rest of an unattended
    # rollback) after basic.target, which nothing waits for: the boot
    # settles first.
    timeout 300 systemctl is-system-running --wait > /dev/null 2>&1 || true
    local u
    for u in hostgraph-recover.service hostgraph-recover-late.service; do
        [ "$(systemctl show -p ConditionResult --value $u)" = yes ] || continue
        unit_ran=yes
        [ "$(systemctl show -p Result --value $u)" = success ] ||
            reasons+="$u failed ($(systemctl show -p ExecMainStatus --value $u)); "
    done
    # Every boot of the recovery: the ones that requested its reboots
    # (R2': the `rebooted` mark's `boots`, a v=1 mark's `boot`), and this
    # one. Here only the boot that put the files back changes anything:
    # one reboot.
    local b1="" bb
    if [ -n "$rid" ] && [ -f "$STATE/tx/$rid/rebooted" ]; then
        b1=$(sed -n 's/^boots=//p' "$STATE/tx/$rid/rebooted")
        [ -n "$b1" ] || b1=$(sed -n 's/^boot=//p' "$STATE/tx/$rid/rebooted")
    fi
    : > "$W/unit.log"
    for bb in $b1; do
        journalctl -b "${bb//-/}" -u hostgraph-recover.service -u hostgraph-recover-late.service --no-pager >> "$W/unit.log" 2>&1 || reasons+="journal of boot $bb unreadable; "
    done
    [ "$(echo $b1 | wc -w)" -le 1 ] || reasons+="$(echo $b1 | wc -w) reboots (a boot after the first changed something again); "
    # The guard's record of every boot since the crash: kernels, overrides.
    local bk="" gboots=0
    if [ -f "$GUARD_D/boots.log" ]; then
        bk=$(awk '{print $2}' "$GUARD_D/boots.log" | paste -sd, -)
        gboots=$(wc -l < "$GUARD_D/boots.log")
        ! grep -q ' rearm-failed$' "$GUARD_D/boots.log" || reasons+="the guard could not set the one-boot override at boot; "
        # A boot-crash failpoint's crash at boot is one more boot.
        local xb=0
        case $mode in boot-early-files | boot-between | boot-late) xb=1 ;; esac
        [ "$gboots" = $(( $(echo $b1 | wc -w) + 1 + xb )) ] || reasons+="$gboots boots since the crash, $(echo $b1 | wc -w) reboot(s) requested${xb/1/, one boot-crash}; "
    else
        reasons+="no guard record of the boots; "
    fi
    journalctl -b -u hostgraph-recover.service -u hostgraph-recover-late.service --no-pager >> "$W/unit.log" 2>&1 || true
    local rebooted=no
    if [ -n "$b1" ]; then
        rebooted=yes
        case " $b1 " in *" $(cat /proc/sys/kernel/random/boot_id) "*) reasons+="the rollback's reboot was requested in this boot; " ;; esac
        # R1, R3: no unit call by the boot parts.
        if grep -E 'units: (stopped|started|restarted|reloaded|daemon-reload|reset)' "$W/unit.log" | grep -v ' as files ' | grep -q .; then reasons+="a unit call by the boot parts; "; fi
    fi
    local u0 u1 unit_s=-
    u0=$(systemctl show -p ExecMainStartTimestampMonotonic --value hostgraph-recover.service)
    u1=$(systemctl show -p ExecMainExitTimestampMonotonic --value hostgraph-recover.service)
    [ "${u0:-0}" = 0 ] || [ "${u1:-0}" = 0 ] || unit_s=$(python3 -c "import sys; print('%.1f' % ((int(sys.argv[2]) - int(sys.argv[1])) / 1e6))" "$u0" "$u1")
    [ -z "$(our_markers)" ] || reasons+="marker left; "
    case $mode in
    boot-early-files | boot-early-reboot | boot-between | boot-late)
        [ -n "$rid" ] && [ -e "$STATE/tx/$rid/test-boot-crash" ] || reasons+="the boot-crash failpoint did not fire; " ;;
    esac
    local armed_left=no
    case $mode in try-*) check_try ;; esac
    if [ $unit_ran = no ] && [ -n "$rid" ] && [ "$(rb_status "$rid")" = finished ] && [ -z "$(our_markers)" ]; then
        # A random crash after the rollback had ended.
        [ "$mode" = random ] || reasons+="rollback ended without a crash at its failpoint; "
        ended_first=1
    elif [ $unit_ran = no ]; then
        # Nothing was pending at boot: the crash came before the rollback
        # was durably started. Then no action may be in its log.
        if [ -n "$rid" ] && grep -q '"rb_step"' "$STATE/tx/$rid/events.jsonl" 2>/dev/null; then
            reasons+="actions logged but no marker at boot; "
        fi
        "$HG" rollback --state-dir "$STATE" "$tx" "${TOARGS[@]}" > "$W/rerun.out" 2>&1 || reasons+="rerun exit $?; "
        rerun=1
        rid=$(rb_tx "$tx")
    fi
    if [ -n "$rid" ] && [ -f "$STATE/tx/$rid/meta.json" ]; then
        st=$(rb_status "$rid")
        if [ -f "$STATE/tx/$rid/completed" ]; then
            by=rollback.sh
            st=$(sed -n 's/^status=//p' "$STATE/tx/$rid/completed")
        fi
        [ "$st" = finished ] || reasons+="rollback status $st; "
    else
        reasons+="no rollback transaction; "
    fi
    # CRASH_MAXCOPY below big.bin's 2 MiB: the session (ended: not
    # try-window, try-pre-change) kept the 1.0 .deb with big.bin's member;
    # the fingerprint's contents show it came back.
    if [ ${#MAXCOPY[@]} -gt 0 ] && [ "${CRASH_MAXCOPY}" -lt 2097152 ]; then
        case $mode in
        try-window* | try-pre-change) ;;
        *)
            python3 - "$STATE/tx/$(cat "$W/tx")/meta.json" <<'PY' || reasons+="no kept .deb member for big.bin; "
import json, sys
m = json.load(open(sys.argv[1]))
ok = any(mb.get("path") == "/usr/share/hostgraph-testpkg/big.bin" and not mb.get("error")
         for d in (m.get("packages") or {}).get("debs") or [] if d.get("deb")
         for mb in d.get("members") or [])
sys.exit(0 if ok else 1)
PY
            ;;
        esac
    fi
    case $mode in
    nobin-* | try-nobin-*)
        [ -e "$W/nobin.removed" ] || reasons+="crashed before the binary was removed; "
        if [ $rerun = 0 ] && [ $ended_first = 0 ]; then
            [ $by = rollback.sh ] || reasons+="not finished by rollback.sh; "
            grep -q 'by rollback.sh' "$W/unit.log" || reasons+="unit log without rollback.sh; "
        fi
        ;;
    *) [ $by = binary ] || reasons+="finished by $by; " ;;
    esac
    # The restart unit: at boot nothing restarts it (R3); this boot
    # started from the restored drop-in (the one reboot, R2), or a
    # person's rerun restarted it.
    local r_state=-
    if [ -z "$TO" ]; then
        r_state=$(cat /run/hgcrash-r.state 2> /dev/null || echo none)
        [ "$r_state" = before ] || reasons+="$RUNIT ran with state \"$r_state\" in this boot, want \"before\"; "
    fi
    # Jobs the boot unit queued (--no-block) have run (the boot settled above).
    ! systemctl list-jobs --no-legend 2>/dev/null | grep -q hostgraph-testpkg || reasons+="a job of hostgraph-testpkg still queued; "
    fp > "$W/after.fp"
    # Exactly as the reference, except the mtimes of the directories
    # without a `final` (both runs give them the time they ran).
    local same=yes exempt other exp_fp exp_nf=$REF/no_final.json
    case $mode in
    try-pre-change)
        # Nothing of the session ran: the state before it, exactly.
        exp_fp=$REF/before.fp
        echo '[]' > "$W/none.json"
        exp_nf=$W/none.json ;;
    try-window*) exp_fp=$REF/try-window.fp ;;
    *) exp_fp=$(expected) ;;
    esac
    if [ "$mode" != try-pre-change ]; then
        no_final "$W/no_final.json"
        cmp -s "$W/no_final.json" "$REF/no_final.json" || reasons+="no_final differs from the reference's; "
    fi
    read -r exempt other < <(fpcmp "$exp_fp" "$W/after.fp" "$exp_nf")
    [ "$other" = 0 ] || same=no
    [ "$other" = 0 ] || reasons+="fingerprint: $other paths differ from the reference; "
    [ ! -f "$W/dirty_start" ] || reasons+="the host was not clean at the start: $(cat "$W/dirty_start") paths differed from the reference run's start (an earlier iteration's leftovers; dirty.fpdiff); "
    local chained=""
    if [ -n "$TO" ]; then
        # A full rollback after the recovered --to: from the state the
        # --to left, by its `final` events; after a --to finished by
        # rollback.sh (which records nothing), by its plan rebuilt and
        # checked against the host.
        local rc=0
        "$HG" rollback --state-dir "$STATE" "$tx" > "$W/full.out" 2>&1 || rc=$?
        if [ $by = rollback.sh ] && ! grep -q 'left, finished by rollback.sh' "$W/full.out"; then
            chained=fail
            reasons+="full rollback after a --to by rollback.sh: not planned from the rebuilt state; "
        elif [ $rc != 0 ]; then
            chained=fail
            reasons+="full rollback after --to: exit $rc; "
        else
            fp > "$W/full.fp"
            no_final "$W/nf_full.json" no_final
            no_final_both "$W/nf_both.json" "$W/nf_full.json" "$W/no_final.json"
            local e2 o2
            read -r e2 o2 < <(fpcmp "$REF/before.fp" "$W/full.fp" "$W/nf_both.json")
            chained=ok
            [ "$o2" = 0 ] || { chained=fail; reasons+="full rollback after --to: $o2 paths differ from the state before the session; "; }
        fi
        chained=" chained=$chained"
    fi
    local result=ok
    [ -z "$reasons" ] || result=fail
    if [ $result = fail ]; then
        # Evidence that cleanup and the next iteration leave alone.
        local keep
        keep=/var/tmp/hg-crash-fail/$(date -u +%Y%m%dT%H%M%S)-$mode
        mkdir -p "$keep"
        cp -a "$W"/*.out "$W"/*.fp "$W"/*.json "$W"/fpdiff "$W"/dirty.fpdiff "$W"/unit.log "$W"/tx "$keep"/ 2>/dev/null || true
        cp -a "$STATE" "$keep"/state 2>/dev/null || true
        reasons+="evidence in $keep; "
    fi
    local tryx=""
    case $mode in try-*) tryx=" decision=${dec:--} decided_by=\"${dby:--}\" armed_left=$armed_left" ;; esac
    # The session's objects judged (without final events: try-window*,
    # try-pre-change), how many and how long it took.
    local erx=""
    if [ -n "$rid" ] && [ -f "$STATE/tx/$rid/meta.json" ]; then
        erx=$(python3 -c 'import json, sys
e = json.load(open(sys.argv[1])).get("end_state")
print(" judged=%d/%dms" % (e["judged"], e["ms"]) if e else "")' "$STATE/tx/$rid/meta.json" 2> /dev/null || true)
    fi
    echo "result $result mode=$mode$tryx$erx unit_ran=$unit_ran by=$by rerun=$rerun ended_first=$ended_first identical=$same no_final_mtimes=$exempt other_diffs=$other unit_s=$unit_s rebooted=$rebooted reboots=$(echo $b1 | wc -w) boots=$gboots boot_kernels=${bk:--} r_state=$r_state$chained kernel=$(uname -r) ${reasons:+reasons=\"${reasons%; }\"}"
}

# The `try` part of check (step 7): the decision, its record, the armed
# marker, the session's end; try-dec-confirmed: nothing rolled back, the
# session's changes kept, then a person's rollback (the check goes on
# from it). Sets check's dec, dby, armed_left, reasons, rid, rerun.
check_try() {
    local want=expired j=$STATE/tx/$tx/try.jsonl
    case $mode in try-dec-confirmed) want=confirmed ;; try-dec-requested) want=requested ;; esac
    dec=$(sed -n 's/^kind=//p' "$STATE/tx/$tx/decision" 2> /dev/null)
    dby=$(sed -n 's/^by=//p' "$STATE/tx/$tx/decision" 2> /dev/null)
    [ "$dec" = "$want" ] || reasons+="decision ${dec:-none}, want $want; "
    case $mode in
    try-window* | try-pre-change) [ "$dby" = "recover (boot)" ] || reasons+="decided by ${dby:-nobody}, want recover (boot); " ;;
    try-dec-expired | try-rb-* | try-nobin-rb-*) [ "$dby" = watcher ] || reasons+="decided by ${dby:-nobody}, want the watcher; " ;;
    try-dec-confirmed) [ "$dby" = confirm ] || reasons+="decided by ${dby:-nobody}, want confirm; " ;;
    esac
    [ $unit_ran = yes ] || reasons+="the boot units did not run (an armed try); "
    if [ -e "$ARMED/$tx" ]; then
        if [ "${mode#try-nobin-}" != "$mode" ]; then
            # Option (a): rollback.sh --pending finishes the rollback and
            # leaves the armed marker; `recover` with the binary back
            # settles it (docs/try.md -> Limits).
            armed_left=yes
            "$HG" recover > "$W/recover.out" 2>&1 || true
            [ ! -e "$ARMED/$tx" ] || reasons+="armed marker left after recover; "
        else
            reasons+="armed marker left; "
        fi
    fi
    case $mode in
    try-window*)
        local ec
        ec=$(sed -n 's/^E|\([a-z_]*\)|.*/\1/p' "$STATE/tx/$tx/end_state" 2> /dev/null | head -n 1)
        [ "$ec" = boot ] || reasons+="the session's end case ${ec:-none}, want boot; "
        grep -qx before "$LASTF" || reasons+="the last write's file is not back; " ;;
    try-dec-requested)
        grep -q '"type":"requested"' "$j" || reasons+="no requested record; "
        ! grep -q '"type":"expired"' "$j" || reasons+="an expired record; " ;;
    try-dec-confirmed)
        [ -z "$rid" ] || reasons+="rolled back though confirmed ($rid); "
        grep -q '"type":"confirmed"' "$j" || reasons+="no confirmed record; "
        # The session's files kept (packages and units: another boot).
        fp > "$W/kept.fp"
        cmp -s <(sed '/^== packages$/,$d' "$W/session.fp") <(sed '/^== packages$/,$d' "$W/kept.fp") || reasons+="the confirmed session's files changed; "
        "$HG" rollback --state-dir "$STATE" "$tx" > "$W/rerun.out" 2>&1 || reasons+="the person's rollback after confirm: exit $?; "
        rerun=1
        rid=$(rb_tx "$tx") ;;
    esac
}

# ready: booted, the boot units done, and the rollback at its end (its
# marker gone, or a person needed): the driver checks then. A rollback
# that leaves its marker without either is not ready: the driver's 20
# minutes end it as a failure.
cmd_ready() {
    local st rid u
    st=$(timeout 10 systemctl is-system-running --wait 2> /dev/null) || true
    case $st in running | degraded) ;; *) echo "not ready: $st"; return 3 ;; esac
    for u in hostgraph-recover.service hostgraph-recover-late.service; do
        [ "$(systemctl show -p ActiveState --value $u)" != activating ] || { echo "not ready: $u is running"; return 3; }
    done
    rid=$(rb_tx "$(cat "$W/tx" 2> /dev/null)")
    if [ -n "$(our_markers)" ] && ! { [ -n "$rid" ] && [ -f "$STATE/tx/$rid/needs_person" ]; }; then
        echo "not ready: the rollback is pending (a reboot of it under way?)"; return 3
    fi
    echo ready
}

# The crash test's guard (a test unit, not Hostgraph's): ordered before
# hostgraph-recover.service, it runs at every boot while an iteration's
# file exists ($GUARD_D/iteration; without it, an orphaned unit does
# nothing). Each boot: logged with its kernel ($GUARD_D/boots.log, the
# check's `boot_kernels`); on a kernel target the one-boot override
# (grub-reboot ENTRY, never the saved default) set again, at most twice
# per iteration (R2' allows two reboots), so every boot of the
# iteration runs that kernel; from the fifth boot of an iteration on,
# both boot units held (a false condition in a /run drop-in). A failed
# override is logged (`rearm-failed`): the check fails.
GUARD_D=/var/tmp/hg-crash-guard
GUARD_U=hgt-crash-guard.service
cmd_guard() {
    case $1 in
    on) # ENTRY|-
        mkdir -p $GUARD_D
        if [ "$2" = - ]; then
            rm -f $GUARD_D/entry
        else
            # Every part of the id (submenu>entry) is a menu id in grub.cfg.
            local part
            for part in $(printf '%s\n' "$2" | tr '>' ' '); do
                grep -qF "'$part'" /boot/grub/grub.cfg || die "guard on: '$part' is not a menu id in /boot/grub/grub.cfg"
            done
            echo "$2" > $GUARD_D/entry
        fi
        cat > $GUARD_D/guard.sh <<'GUARD'
#!/bin/sh
G=/var/tmp/hg-crash-guard
[ -f $G/iteration ] || exit 0
n=$(sed -n 's/^boots=//p' $G/iteration)
r=$(sed -n 's/^rearms=//p' $G/iteration)
n=$((${n:-0} + 1))
r=${r:-0}
note=
if [ -s $G/entry ] && [ "$r" -lt 2 ]; then
    if grub-reboot "$(cat $G/entry)" > /dev/null 2>&1 && sync -f /boot/grub/grubenv; then
        r=$((r + 1))
        note=rearmed
    else
        note=rearm-failed
    fi
fi
printf 'boots=%s\nrearms=%s\n' $n $r > $G/iteration.tmp && mv -f $G/iteration.tmp $G/iteration
echo "$(cat /proc/sys/kernel/random/boot_id) $(uname -r) $note" >> $G/boots.log
sync
[ $n -ge 5 ] || exit 0
for u in hostgraph-recover hostgraph-recover-late; do
    mkdir -p /run/systemd/system/$u.service.d
    printf '[Unit]\nConditionPathExists=/nonexistent/hgt-crash-guard\n' > /run/systemd/system/$u.service.d/hgt-crash-guard.conf
done
systemctl daemon-reload
echo "hgt-crash-guard: boot $n of the iteration: Hostgraph's boot units held"
GUARD
        printf '[Unit]\nDescription=Hostgraph crash test: kernel override and boot-loop guard\nDefaultDependencies=no\nAfter=local-fs.target\nBefore=hostgraph-recover.service hostgraph-recover-late.service sysinit.target\nRequiresMountsFor=/boot/grub /var/tmp\n[Service]\nType=oneshot\nExecStart=/bin/sh %s\n[Install]\nWantedBy=sysinit.target\n' "$GUARD_D/guard.sh" > /etc/systemd/system/$GUARD_U
        systemctl daemon-reload
        systemctl enable $GUARD_U 2> /dev/null || die "cannot enable $GUARD_U"
        echo "guard on entry=${2}"
        ;;
    iter) # a new iteration: its count and boots from zero
        [ -f /etc/systemd/system/$GUARD_U ] || die "guard not on"
        printf 'boots=0\nrearms=0\n' > $GUARD_D/iteration.tmp && mv -f $GUARD_D/iteration.tmp $GUARD_D/iteration
        : > $GUARD_D/boots.log
        sync
        ;;
    off)
        rm -f $GUARD_D/iteration
        systemctl disable $GUARD_U > /dev/null 2>&1 || true
        rm -f /etc/systemd/system/$GUARD_U
        rm -rf $GUARD_D
        local u
        for u in hostgraph-recover hostgraph-recover-late; do
            rm -f /run/systemd/system/$u.service.d/hgt-crash-guard.conf
            rmdir /run/systemd/system/$u.service.d 2> /dev/null || true
        done
        systemctl daemon-reload
        ;;
    *) die "usage: node.sh guard on ENTRY|- | iter | off" ;;
    esac
}

cmd_cleanup() {
    cmd_guard off
    for m in $(our_markers); do rm -f "$m"; done
    disarm_ours
    [ ! -e "$T1" ] || chattr -R -i -a "$T1" 2>/dev/null || true
    [ ! -e "$T2" ] || chattr -R -i -a "$T2" 2>/dev/null || true
    pkg_reset
    r_reset
    sh "$E2E/bootheal.sh" remove crash
    rm -rf "$HEALDIR"
    systemctl stop "$NETHEAL.timer" "$NETHEAL.service" > /dev/null 2>&1 || true
    rm -rf "$W" "$T2" "$REF" "$NOBIN" /var/tmp/hg-crash-mode.tmp
    rmdir /etc/hostgraph-test 2>/dev/null || true
    "$HG" recover --install-unit > /dev/null
}

[ "$(id -u)" = 0 ] || die "must run as root"
case ${1:-} in
reference) cmd_reference ;;
arm) [ $# = 2 ] || die "usage: node.sh arm MODE"; cmd_arm "$2" ;;
status) cmd_status ;;
script) cmd_script ;;
check) [ $# = 2 ] || die "usage: node.sh check MODE"; cmd_check "$2" ;;
ready) cmd_ready ;;
cleanup) cmd_cleanup ;;
guard) [ $# -ge 2 ] || die "usage: node.sh guard on ENTRY|- | iter | off"; cmd_guard "$2" "${3:-}" ;;
*) sed -n '2,25p' "$0" >&2; exit 2 ;;
esac
