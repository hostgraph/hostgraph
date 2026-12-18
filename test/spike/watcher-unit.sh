#!/usr/bin/env bash
# Spike 1c (phase 3, step 1): the watcher's unit. Run from the driver:
#
#   test/spike/watcher-unit.sh ALIAS
#
# Over fresh SSH logins (no connection sharing) to the test machine:
#   1. a transient unit started by `systemd-run` with NetworkNamespacePath=
#      and Restart=on-failure runs in the namespace (`ip -j addr` shows
#      only the namespace's links) and restarts after kill -9;
#   2. it survives the end of the login that started it, first as
#      configured, then with logind's KillUserProcesses=yes, where a
#      `nohup sleep` of the same login must die (the control). The drop-in
#      also sets KillExcludeUsers=nobody: while that list is empty, logind
#      never kills root's processes, so `KillExcludeUsers=` alone changes
#      nothing for root (systemd 259; docs/notes.md -> Spike 1c);
#   3. after `systemctl stop`, the same name can be started again (with
#      and without --collect; a failed unit stays loaded until reset-failed);
#   4. `systemctl is-active` from another login (the backstop) sees it.
# The logind drop-in is removed and logind reloaded (or restarted) at the
# end, also on failure; nothing else on the host changes. Output: RESULT
# lines on stdout.
set -u
HOST=${1:?usage: watcher-unit.sh ALIAS}
r() { ssh -o ControlMaster=no -o ControlPath=none -o ConnectTimeout=10 -o BatchMode=yes "$HOST" "$@"; }
say() { printf '%s %s\n' "$(date -u +%H:%M:%S)" "$*"; }
U=hostgraph-spike-1c
NS=hgs1c
DROP=/etc/systemd/logind.conf.d/90-hg-spike-1c.conf

logind_apply() {
    # logind rereads its configuration on reload where it can (systemd 256+:
    # CanReload), else it is restarted (sessions survive a logind restart).
    r 'if [ "$(systemctl show -p CanReload --value systemd-logind)" = yes ]; then systemctl reload systemd-logind && echo reload; else systemctl restart systemd-logind && echo restart; fi'
}
cleanup() {
    r "systemctl stop $U.service >/dev/null 2>&1; systemctl reset-failed $U.service >/dev/null 2>&1
       rm -f $DROP; rmdir /etc/systemd/logind.conf.d 2>/dev/null; ip netns del $NS 2>/dev/null
       pkill -f 'sleep 7777' 2>/dev/null; true" >/dev/null
    say "cleanup: logind $(logind_apply)"
}
trap cleanup EXIT

say "== $HOST: $(r 'systemctl --version | head -n 1; uname -r' | tr '\n' ' ')"
say "logind KillUserProcesses: $(r 'busctl get-property org.freedesktop.login1 /org/freedesktop/login1 org.freedesktop.login1.Manager KillUserProcesses 2>&1')"
say "logind CanReload: $(r 'systemctl show -p CanReload --value systemd-logind')"
r "ip netns del $NS 2>/dev/null; ip netns add $NS && ip -n $NS link add hgs1cd type dummy && ip -n $NS link set hgs1cd up"

start_unit() { # extra systemd-run options; started from a login that ends at once
    r "systemd-run --quiet --unit $U -p NetworkNamespacePath=/run/netns/$NS -p Restart=on-failure -p RestartSec=1 $* \
        /bin/sh -c 'ip -j addr > /run/$U.addr; echo \$\$ >> /run/$U.pids; exec sleep 7777'; echo started"
}

# 1. Namespace and restart.
start_unit >/dev/null; sleep 2
links=$(r "python3 -c 'import json; print(sorted(l[\"ifname\"] for l in json.load(open(\"/run/$U.addr\"))))'")
say "RESULT 1c ns: the unit sees links $links (expected: lo, hgs1cd only)"
p1=$(r "systemctl show -p MainPID --value $U.service")
r "kill -9 $p1"; sleep 3
p2=$(r "systemctl show -p MainPID --value $U.service"); st=$(r "systemctl is-active $U.service")
say "RESULT 1c restart: MainPID $p1 killed -9 -> $p2, $st, NRestarts $(r "systemctl show -p NRestarts --value $U.service")"

# 4. The backstop's view, from another login.
say "RESULT 1c is-active from another login: $(r "systemctl is-active $U.service")"

# 3. Name reuse.
r "systemctl stop $U.service"
say "after stop: LoadState $(r "systemctl show -p LoadState --value $U.service"), ActiveState $(r "systemctl show -p ActiveState --value $U.service")"
say "RESULT 1c reuse after stop (no --collect): $(start_unit 2>&1 | tr '\n' ' ')"
r "systemctl kill -s KILL $U.service; systemctl stop $U.service" >/dev/null 2>&1
# A unit that failed (Restart=no, exit 1) stays loaded as failed.
r "systemd-run --quiet --unit $U -p NetworkNamespacePath=/run/netns/$NS /bin/sh -c 'exit 1'"; sleep 1
say "failed unit: $(r "systemctl is-failed $U.service") LoadState $(r "systemctl show -p LoadState --value $U.service")"
say "RESULT 1c reuse after failure, no reset-failed: $(start_unit 2>&1 | tr '\n' ' ')"
r "systemctl reset-failed $U.service" >/dev/null 2>&1
say "RESULT 1c reuse after failure, reset-failed: $(start_unit 2>&1 | tr '\n' ' ')"
r "systemctl stop $U.service" >/dev/null 2>&1
r "systemd-run --quiet --collect --unit $U -p NetworkNamespacePath=/run/netns/$NS /bin/sh -c 'exit 1'"; sleep 1
say "RESULT 1c --collect: after a failure LoadState $(r "systemctl show -p LoadState --value $U.service"); restart by name: $(start_unit 2>&1 | tr '\n' ' ')"

# 2. Survives the end of the login (as configured, then KillUserProcesses=yes).
login_end() { # LABEL: start the unit and a control from one login, end it, check
    r "systemctl stop $U.service; systemctl reset-failed $U.service" >/dev/null 2>&1
    r "systemd-run --quiet --unit $U -p NetworkNamespacePath=/run/netns/$NS -p Restart=on-failure /bin/sleep 7777
       nohup sleep 7778 </dev/null >/dev/null 2>&1 &
       echo \$! > /run/$U.control; cat /proc/self/cgroup" > /dev/null
    sleep 3
    say "RESULT 1c login end ($1): unit $(r "systemctl is-active $U.service"), control nohup sleep $(r "kill -0 \$(cat /run/$U.control) 2>/dev/null && echo alive || echo killed")"
    r "pkill -f 'sleep 7778'; true" >/dev/null 2>&1
}
login_end "KillUserProcesses as configured"
r "mkdir -p /etc/systemd/logind.conf.d && printf '[Login]\nKillUserProcesses=yes\nKillExcludeUsers=nobody\n' > $DROP"
say "logind with the drop-in: $(logind_apply), KillUserProcesses $(r 'busctl get-property org.freedesktop.login1 /org/freedesktop/login1 org.freedesktop.login1.Manager KillUserProcesses 2>&1')"
login_end "KillUserProcesses=yes, KillExcludeUsers=nobody"
