# Sourced by every scenario. Provides:
#   setup NAME [--allow-tmpfs]
#                    per-scenario dirs: $S=$HG_E2E_DIR/NAME (scratch, state),
#                    $E=/etc/hostgraph-test/NAME; removed again on exit.
#                    Fails if the state dir is on tmpfs (fsync is free there
#                    and hides durability behaviour), unless --allow-tmpfs
#   hg ARGS...       hostgraph trace --state-dir $STATE ARGS...
#   txdir            the newest transaction dir of this scenario
#   pycheck          run python assertions from stdin (see hgcheck.py)
#   shell_home       scratch $HOME for interactive sessions; its .bashrc sets
#                    PS1='TP\$ ' (append more with `>> "$S/home/.bashrc"`)
#   ptyrun           run python from stdin with an interactive session kit:
#                    Pty (hgpty.py), begin(), run(p, line), PROMPT, ENV, S, E,
#                    STATE, HG, txdirs(), events(txdir), meta(txdir)
#   sha FILE         sha256 of a file
#   rb ARGS...       hostgraph rollback --state-dir $STATE ARGS...
#   treefp DIR [--no-mtime REL]...
#                    tree fingerprint for rollback checks (hgcheck.py treefp);
#                    directory mtimes included unless excluded
#   rbcheck DIR SCRIPT
#                    fingerprint DIR, run SCRIPT (bash) in a session, roll it
#                    back, and require DIR to be as before; $RBTX is the
#                    session's txid, $S/rb.out the rollback's output
#   linked DIR NAME...
#                    the names (relative to DIR) are one inode
#   pkg_setup        package scenarios: hostgraph-testpkg must not be
#                    installed; $PKGS holds hostgraph-testpkg_{1.0,2.0}_all.deb;
#                    the account files its maintainer scripts rewrite are
#                    put back on exit, after the package is purged
#   pkgstate         the test package's state: dpkg-query, --verify, --audit,
#                    its files, its user and group, its unit's enablement
#   netns_setup      network scenarios (phase 2 step 13): a private network
#                    namespace $NETNS for the whole scenario, lo up; removed on
#                    exit. The host's firewall and routes are never touched
#   nsrun CMD...     run CMD in $NETNS (nsenter: only the network namespace)
#   nshg ARGS...     hostgraph trace --state-dir $STATE ARGS..., in $NETNS
#   nsrb ARGS...     hostgraph rollback --state-dir $STATE ARGS..., in $NETNS
#   net_host_setup   scenarios that change the HOST's firewall: skip unless
#                    this target is in net-allowed (agreed with the maintainer)
#                    or HG_NET_OK=1; arm the safety net (heal at +3 min,
#                    heal and reboot at +8 min; heal at once when the
#                    scenario fails). Heal: ufw disabled and /etc/ufw put
#                    back first, then the ruleset, then ufw's sysctl keys
#   net_host_pass    the scenario passed: the safety net is cancelled on exit
#   die MSG          fail the scenario
#   skip MSG         skip the scenario (exit 77)
set -euo pipefail

H=$HG_HELPER
export H

die() { echo "FAIL: $*" >&2; exit 1; }
skip() { echo "skip: $*"; exit 77; }
sha() { sha256sum "$1" | cut -d' ' -f1; }

setup() {
    NAME=$1
    local allow_tmpfs=0
    [ "${2:-}" = --allow-tmpfs ] && allow_tmpfs=1
    S=${HG_E2E_DIR:-/var/tmp/hg-e2e}/$NAME
    E=/etc/hostgraph-test/$NAME
    STATE=$S/state
    export NAME S E STATE
    rm -rf "$S" "$E"
    mkdir -p "$S" "$E"
    trap cleanup EXIT
    # A `set -e` stop says where (a scenario that ends with exit 1 and no
    # word is otherwise undiagnosable): the command, file, line and the
    # calling functions. Inherited by functions (-E); only the main shell
    # speaks (in a `$(...)` the caller may handle the failure).
    set -E
    trap 'hg_err_rc=$?; [ "$BASHPID" = "$$" ] && echo "STOP (set -e, rc $hg_err_rc): ${BASH_SOURCE[0]##*/}:$LINENO: $BASH_COMMAND${FUNCNAME[0]:+ (in ${FUNCNAME[*]})}" >&2' ERR
    if [ $allow_tmpfs = 0 ] && [ "$(stat -f -c %T "$S")" = tmpfs ]; then
        die "$S is on tmpfs; use a disk-backed HG_E2E_DIR or setup $NAME --allow-tmpfs"
    fi
}

cleanup() {
    local rc=$?
    # A risk-zone record of the scenario's own files is the session's own
    # change taken for an outside one (rb-external makes them on purpose:
    # EXPECT_EXTERNAL=1).
    if [ $rc = 0 ] && [ -z "${EXPECT_EXTERNAL:-}" ] && [ -d "$S" ]; then
        python3 "$E2E/hgcheck.py" stray-externals "$S" || rc=1
    fi
    if [ -n "${CLEANUP_HOOK:-}" ]; then eval "$CLEANUP_HOOK" || true; fi
    # A pending marker of the scenario's state dir: a failure of its own
    # if the scenario passed; removed either way, so that no later
    # scenario's `recover` finds it.
    local f
    for f in /var/lib/hostgraph/pending/*; do
        [ -f "$f" ] || continue
        case $(sed -n 's/^state_dir=//p' "$f") in
        "$S" | "$S"/*)
            if [ $rc = 0 ]; then echo "FAIL: a pending marker is left: $f" >&2; rc=1; fi
            rm -f "$f" ;;
        esac
    done
    # A session of the scenario still running (a `try` whose supervisor
    # the scenario killed): its processes and its cgroup go. A failure if
    # the scenario passed.
    local t cg
    for t in "$S"/state/tx/* "$S"/state/*/tx/*; do
        [ -d "$t" ] || continue
        cg=/sys/fs/cgroup/hostgraph/${t##*/}
        [ -d "$cg" ] || continue
        # (Read, not `-s`: a file in cgroupfs always has size 0.)
        if [ -n "$(cat "$cg/cgroup.procs" 2> /dev/null)" ]; then
            if [ $rc = 0 ]; then echo "FAIL: session ${t##*/} still runs: $(tr '\n' ' ' < "$cg/cgroup.procs")" >&2; rc=1; fi
            echo 1 > "$cg/cgroup.kill" 2>/dev/null || true
            for _ in 1 2 3 4 5 6 7 8 9 10; do [ -n "$(cat "$cg/cgroup.procs" 2> /dev/null)" ] || break; sleep 0.2; done
        fi
        rmdir "$cg" 2>/dev/null || true
    done
    chattr -R -i -a "$E" 2>/dev/null || true
    rm -rf "$S" "$E"
    rmdir /etc/hostgraph-test 2>/dev/null || true
    rmdir "${HG_E2E_DIR:-/var/tmp/hg-e2e}" 2>/dev/null || true
    exit $rc
}

hg() { "$HG_BIN" trace --state-dir "$STATE" "$@"; }

# The newest session (not a rollback) in $STATE, by name: txids begin
# with their start time, and a rollback writes into its session's
# directory, so modification times do not order them. No pipe: under
# pipefail, a reader that stops early fails the caller with ls's SIGPIPE
# (`TX=$(...)` then exits the scenario without a word).
hg_newtx() {
    local t
    for t in $(ls -r "$STATE/tx" 2> /dev/null); do
        # A session's directory appears with its meta.json (a `try`'s
        # says `arming` before its try.jsonl exists); a rollback's may
        # not have one yet.
        [ -e "$STATE/tx/$t/meta.json" ] || continue
        grep -q '"kind":"rollback"' "$STATE/tx/$t/meta.json" && continue
        echo "$t"
        return 0
    done
    return 0
}

netns_setup() {
    NETNS=hgt-$NAME
    export NETNS
    ip netns del "$NETNS" 2>/dev/null || true
    ip netns add "$NETNS"
    CLEANUP_HOOK="ip netns del $NETNS 2>/dev/null; ${CLEANUP_HOOK:-}"
    nsrun ip link set lo up
}
nsrun() { nsenter --net="/run/netns/$NETNS" "$@"; }
nshg() { nsrun "$HG_BIN" trace --state-dir "$STATE" "$@"; }
nsrb() { nsrun "$HG_BIN" rollback --state-dir "$STATE" "$@"; }

net_host_setup() {
    local tgt=${HG_TARGET:-}
    if [ "${HG_NET_OK:-}" != 1 ] && ! { [ -n "$tgt" ] && grep -qx "$tgt" "$E2E/net-allowed"; }; then
        skip "host firewall tests not agreed for ${tgt:-this machine} yet (test/e2e/net-allowed)"
    fi
    NETW=/var/tmp/hg-e2e-net-$NAME
    rm -rf "$NETW"
    mkdir -p "$NETW"
    if [ -d /sys/module/nf_tables ] && command -v nft >/dev/null; then nft list ruleset > "$NETW/nft"; fi
    iptables-save > "$NETW/ipt4" 2>/dev/null || true
    ip6tables-save > "$NETW/ipt6" 2>/dev/null || true
    # ufw keeps its state in /etc/ufw (ENABLED=yes, user rules): a copy is
    # put back before anything else, so a reboot cannot load the session's
    # ufw again; with the kernel parameters ufw sets.
    if [ -d /etc/ufw ]; then cp -a /etc/ufw "$NETW/etc-ufw"; fi
    if [ -f /etc/ufw/sysctl.conf ]; then
        for k in $(grep -v '^#' /etc/ufw/sysctl.conf | grep = | cut -d= -f1 | tr / .); do
            sysctl -e "$k"
        done | sed 's/ = /=/' > "$NETW/sysctl"
    fi
    {
        echo '#!/bin/sh'
        echo "# Safety net of scenario $NAME: the firewall as it was before it."
        echo 'command -v ufw >/dev/null && ufw --force disable >/dev/null 2>&1'
        echo "if [ -d $NETW/etc-ufw ]; then"
        echo "    rm -rf /etc/ufw.hg-heal; cp -a $NETW/etc-ufw /etc/ufw.hg-heal && rm -rf /etc/ufw && mv /etc/ufw.hg-heal /etc/ufw"
        echo 'fi'
        echo 'if command -v nft >/dev/null; then'
        echo '    nft flush ruleset 2>/dev/null'
        echo "    [ -s $NETW/nft ] && nft -f $NETW/nft"
        echo 'else'
        echo "    iptables-restore < $NETW/ipt4; ip6tables-restore < $NETW/ipt6"
        echo 'fi'
        echo "[ -s $NETW/sysctl ] && sysctl -q -e -p $NETW/sysctl"
        echo "date -u >> $NETW/healed"
    } > "$NETW/heal.sh"
    chmod +x "$NETW/heal.sh"
    systemctl stop "hg-e2e-heal-$NAME.timer" "hg-e2e-reboot-$NAME.timer" 2>/dev/null || true
    systemd-run --quiet --unit="hg-e2e-heal-$NAME" --on-active=3min "$NETW/heal.sh"
    # The reboot heals first: /etc/ufw as before, so the boot loads no lockout.
    systemd-run --quiet --unit="hg-e2e-reboot-$NAME" --on-active=8min /bin/sh -c "$NETW/heal.sh; /bin/systemctl reboot"
    # The timers are lost on a power cycle: /etc/ufw also goes back at the
    # next boot, before ufw.service loads it.
    if [ -d "$NETW/etc-ufw" ]; then sh "$E2E/bootheal.sh" install "e2e-$NAME" "$NETW"; fi
    NET_PASSED=0
    CLEANUP_HOOK="net_host_exit; ${CLEANUP_HOOK:-}"
}
net_host_pass() { NET_PASSED=1; }
net_host_exit() {
    [ "${NET_PASSED:-0}" = 1 ] || { echo "net: healing now"; "$NETW/heal.sh"; }
    systemctl stop "hg-e2e-heal-$NAME.timer" "hg-e2e-reboot-$NAME.timer" 2>/dev/null || true
    sh "$E2E/bootheal.sh" remove "e2e-$NAME"
    rm -rf "$NETW"
}

# txids sort in creation order (millisecond timestamp first).
# grep -q in a pipeline under pipefail: grep stops reading at the first
# match and the writer may die of SIGPIPE (a false failure, or a false
# pass under `!`). qgrep reads all input.
qgrep() { grep "$@" > /dev/null; }

txdir() { ls -d "$STATE"/tx/* | LC_ALL=C sort | tail -n 1; }

pycheck() {
    python3 -c '
import os, sys
sys.path.insert(0, os.environ["E2E"])
from hgcheck import *
tx = Tx(sys.argv[1])
code = sys.stdin.read()
try:
    exec(compile(code, "<scenario check>", "exec"))
except AssertionError as e:
    print("assertion failed:", e, file=sys.stderr)
    print("events:", file=sys.stderr)
    tx.dump(sys.stderr)
    sys.exit(1)
print("checks ok:", tx.dir)
' "$(txdir)"
}

shell_home() {
    mkdir -p "$S/home"
    printf '%s\n' "PS1='TP\\\$ '" > "$S/home/.bashrc"
}

ptyrun() {
    python3 -c '
import json, os, re, sys
sys.path.insert(0, os.environ["E2E"])
from hgpty import Pty
S, E, STATE, HG = (os.environ[k] for k in ("S", "E", "STATE", "HG_BIN"))
ENV = {"HOME": S + "/home", "TERM": "dumb", "SHELL": "/bin/bash", "LANG": "C.UTF-8",
       "PATH": os.path.dirname(HG) + ":/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"}
# The full prompt inside a session: marker + the scratch .bashrc prompt.
PROMPT = r"\[hgr [0-9a-f]{6}\] TP# "
def begin(env=None, args=()):
    return Pty([HG, "begin", "--state-dir", STATE, *args], env=env or ENV, cwd=S)
def run(p, line, prompt=None):
    p.line(line)
    p.expect(prompt or PROMPT)
def txdirs():
    d = os.path.join(STATE, "tx")
    return sorted(os.path.join(d, x) for x in os.listdir(d)) if os.path.isdir(d) else []
def events(t):
    return [json.loads(l) for l in open(os.path.join(t, "events.jsonl"))]
def meta(t):
    return json.load(open(os.path.join(t, "meta.json")))
code = sys.stdin.read()
exec(compile(code, "<scenario>", "exec"))
'
}

rb() { "$HG_BIN" rollback --state-dir "$STATE" "$@"; }
treefp() { python3 "$E2E/hgcheck.py" treefp "$@"; }

# same_restarts WHAT CMD...: CMD --dry-run restarts nothing and names, each
# with its reason, exactly the units that CMD, run right after it, restarts
# (--no-units: lists), and those it leaves as per-connection instances. A
# unit counts as restarted when CMD says so and its InvocationID is new.
# Output: $S/dry.out, $S/rb.out; CMD's exit code: RC. A difference is a BAD
# line (every leg reports); `no_bad` at the scenario's end fails it.
# (A file, not a variable: every subshell loses that, `... | eq` too.)
bad() { echo "BAD   $*"; : > "$S/.bad"; }
no_bad() { [ ! -e "$S/.bad" ] || die "see the BAD lines"; }
same_restarts() {
    local what=$1 rc=0 u
    shift
    unit_ids > "$S/ids.0"
    "$@" --dry-run > "$S/dry.out" 2>&1 || rc=$?
    [ $rc = 0 ] || [ $rc = 3 ] || { cat "$S/dry.out"; die "$what: dry run: exit $rc"; }
    unit_ids > "$S/ids.1"
    diff "$S/ids.0" "$S/ids.1" || bad "$what: the dry run restarted, started or stopped a unit"
    RC=0
    "$@" > "$S/rb.out" 2>&1 || RC=$?
    unit_ids > "$S/ids.2"
    sed -n -e 's/^  units: restart \([^ ]* (.*\)/restart \1/p' -e 's/^  units (not done: --no-units): restart /listed /p' \
        -e 's/^  units: \([^ ]*: not restarted (per-connection\)/\1/p' "$S/dry.out" | LC_ALL=C sort > "$S/dry.restarts"
    sed -n -e 's/^units: restarted /restart /p' -e 's/^units: not done (--no-units): restart /listed /p' \
        -e 's/^units: \([^ ]*: not restarted (per-connection\)/\1/p' "$S/rb.out" | LC_ALL=C sort > "$S/rb.restarts"
    diff "$S/dry.restarts" "$S/rb.restarts" > "$S/restarts.diff" || { bad "$what: the dry run (<) and the run (>) do not name the same restarts"; cat "$S/restarts.diff"; }
    while read -r what_ u _; do
        [ "$what_" = restart ] || continue
        [ "$(grep -F "$u " "$S/ids.1")" != "$(grep -F "$u " "$S/ids.2")" ] || bad "$what: $u was not restarted"
    done < "$S/rb.restarts"
}
# The test units (hgt-*, hostgraph-test*) and their InvocationIDs.
unit_ids() {
    systemctl show -p Id -p InvocationID 'hgt-*' 'hostgraph-test*' 2> /dev/null | paste -sd ' ' | sed 's/  /\n/g' |
        sed 's/^\(InvocationID=[^ ]*\) \(Id=.*\)$/\2 \1/; s/^Id=//' | LC_ALL=C sort
}

linked() {
    local dir=$1 n first=
    shift
    for n in "$@"; do
        [ -n "$first" ] || first=$(stat -c %d:%i "$dir/$n")
        [ "$(stat -c %d:%i "$dir/$n")" = "$first" ] || die "$dir: $* are not one inode ($n: $(stat -c %d:%i "$dir/$n"), $1: $first)"
    done
}

pkg_setup() {
    dpkg-query -W -f '${db:Status-Status}' hostgraph-testpkg 2>/dev/null | grep -q . && die "hostgraph-testpkg is known to dpkg; purge it first"
    PKGS=$(dirname "$HG_TESTPKG_DEB")
    export PKGS
    mkdir -p "$S/accounts"
    local f
    for f in passwd group shadow gshadow passwd- group- shadow- gshadow- subuid subgid; do
        [ -e "/etc/$f" ] && cp -a "/etc/$f" "$S/accounts/$f"
    done
    CLEANUP_HOOK=pkg_cleanup
}

# adduser and deluser rewrite the account files and their -backups: put
# the contents back (the leak check compares /etc).
pkg_cleanup() {
    systemctl stop hostgraph-testpkg.service >/dev/null 2>&1 || true
    dpkg --purge hostgraph-testpkg >/dev/null 2>&1 || true
    rm -f /var/cache/apt/archives/hostgraph-testpkg_*.deb
    rm -f /var/mail/hostgraph-testpkg   # app-data the postinst writes: rollback leaves it
    local f
    for f in "$S"/accounts/*; do
        [ -e "$f" ] && cat "$f" > "/etc/${f##*/}"
    done
    systemctl daemon-reload || true
    systemctl reset-failed hostgraph-testpkg.service >/dev/null 2>&1 || true
}

pkgstate() {
    systemctl daemon-reload
    dpkg-query -W -f '${Package} ${Version} ${db:Status-Abbrev}\n' hostgraph-testpkg 2>&1 || true
    echo "verify: $(dpkg --verify hostgraph-testpkg 2>&1 | tr '\n' ' ')"
    echo "audit: $(dpkg --audit 2>&1 | tr '\n' ' ')"
    local p
    for p in /etc/hostgraph-testpkg /usr/share/hostgraph-testpkg /usr/lib/systemd/system/hostgraph-testpkg.service \
        /etc/systemd/system/multi-user.target.wants/hostgraph-testpkg.service /var/lib/dpkg/info/hostgraph-testpkg.*; do
        [ -e "$p" ] || [ -L "$p" ] || continue
        find "$p" -printf '%p %m %u %g %y %l\n'
        find "$p" -type f -exec sha256sum {} +
    done | LC_ALL=C sort
    echo "user: $(getent passwd hostgraph-testpkg | cut -d: -f1,6,7) group: $(getent group hostgraph-testpkg | cut -d: -f1)"
    echo "unit: $(systemctl is-enabled hostgraph-testpkg.service 2>&1)"
}

rbcheck() {
    local dir=$1 script=$2 rc=0
    treefp "$dir" > "$S/rb-before.fp"
    hg -- bash -c "$script" || die "session [$script] failed"
    RBTX=$(basename "$(txdir)")
    rb "$RBTX" > "$S/rb.out" 2>&1 || rc=$?
    if [ $rc != 0 ]; then cat "$S/rb.out"; die "rollback of [$script] exit $rc"; fi
    if ! treefp "$dir" | diff "$S/rb-before.fp" - >&2; then
        cat "$S/rb.out"
        die "tree differs after rolling back [$script]"
    fi
}
