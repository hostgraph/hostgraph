#!/usr/bin/env bash
# The lockout Goal of phase 2b (docs/phases/phase-2.md -> Goal -> 2b), run
# from the driver against one test machine over SSH:
#
#   1. arm the safety net on the machine (heal at 4 min, heal and reboot at
#      10 min; and at the next boot, before ufw.service: /etc/ufw as before,
#      test/e2e/bootheal.sh, so a power cycle in the middle cannot boot
#      into the lockout);
#   2. one SSH connection: `hostgraph begin`, `ufw default deny incoming &&
#      ufw --force enable` (no rule for SSH; where the provider's image
#      has an `allow 22/tcp` user rule, Ubuntu, `ufw delete allow 22/tcp`
#      first), `exit`; `show --tree`;
#      during the session, a process outside it (a second SSH connection
#      from the driver) adds a test table, `inet hg_lockout_outside` (a
#      chain without a hook: no traffic passes it), as docker or fail2ban
#      would;
#   3. a new SSH connection from the driver fails (no connection sharing);
#   4. over the first connection (it survives): `hostgraph rollback`;
#   5. a new SSH connection works again; ufw inactive; /etc/ufw as before
#      (the SSH rule back where there was one); the outside table is still
#      there (the rollback left it: not the session's change);
#   6. remove the outside table, disarm the safety net (its heal step
#      restores the ruleset saved before arming, without the table).
#
# Cuts SSH on purpose: run it only at a time agreed with the maintainer.
# REHEARSAL=1 runs `true` instead of ufw (nothing is cut) to check the
# script itself (ufw stays inactive; the SSH rule, where there is one, is
# still deleted and must come back); the safety net is armed all the same.
# The lockout Goal must pass on every target (hg-sandbox, hg-u24 6.8 and
# 5.15, hg-deb13); for 5.15 boot it first: test/matrix/boot-kernel.sh
# hg-u24 5.15 (then default).
#
#     test/goal/lockout.sh hg-deb13          # transcript on stdout
#     REHEARSAL=1 test/goal/lockout.sh hg-deb13
set -u
HOST=${1:?usage: lockout.sh ALIAS}
REHEARSAL=${REHEARSAL:-0}
CMD='ufw default deny incoming && ufw --force enable    # no rule for SSH'
[ "$REHEARSAL" = 1 ] && CMD='true    # rehearsal: nothing is cut'
OUTSIDE='inet hg_lockout_outside'
fresh() { ssh -o ControlMaster=no -o ControlPath=none -o ConnectTimeout=8 -o BatchMode=yes "$HOST" "$@"; }
say() { printf '%s\n' "$*"; }

# The provider's Ubuntu images allow SSH in ufw: the session removes that
# rule, as a real lockout would, and the rollback must put it back.
if fresh 'ufw show added' | grep -qE '^ufw allow 22/tcp( |$)'; then
    CMD="ufw delete allow 22/tcp && $CMD"
fi
fresh 'command -v nft >/dev/null' || { say "no nft on $HOST: cannot add the outside table"; exit 1; }
say "== $HOST: arming the safety net"
fresh 'set -e
W=/var/tmp/hg-goal-lockout; rm -rf $W; mkdir -p $W
cp -a /etc/ufw $W/etc-ufw
{ command -v nft >/dev/null && [ -d /sys/module/nf_tables ] && nft list ruleset; } > $W/nft || true
for k in $(grep -v "^#" /etc/ufw/sysctl.conf | grep = | cut -d= -f1 | tr / .); do sysctl -e $k; done | sed "s/ = /=/" > $W/sysctl
cat > $W/heal.sh <<EOF
#!/bin/sh
# ufw disabled and /etc/ufw put back first: a reboot must not load the lockout.
ufw --force disable >/dev/null 2>&1
rm -rf /etc/ufw.hg-heal; cp -a $W/etc-ufw /etc/ufw.hg-heal && rm -rf /etc/ufw && mv /etc/ufw.hg-heal /etc/ufw
if command -v nft >/dev/null; then nft flush ruleset; [ -s $W/nft ] && nft -f $W/nft; fi
sysctl -q -e -p $W/sysctl
date -u >> $W/healed
EOF
chmod +x $W/heal.sh
systemd-run --quiet --unit=hg-goal-heal --on-active=4min $W/heal.sh
# The reboot heals first: /etc/ufw as before, so the boot loads no lockout.
systemd-run --quiet --unit=hg-goal-reboot --on-active=10min /bin/sh -c "$W/heal.sh; /bin/systemctl reboot"
find /etc/ufw -type f | LC_ALL=C sort | xargs sha256sum > $W/ufw-before.txt
ufw status | head -1' || { say "cannot arm the safety net"; exit 1; }
fresh 'sh -s install lockout /var/tmp/hg-goal-lockout' < "$(dirname "$0")/../e2e/bootheal.sh" ||
    { say "cannot arm the safety net at boot"; fresh 'systemctl stop hg-goal-heal.timer hg-goal-reboot.timer'; exit 1; }

# The session and everything after it over one connection, which ufw lets
# live (established). The driver tests new connections in between, from
# a second terminal: a FIFO feeds the first connection.
F=$(mktemp -d)
mkfifo "$F/in"
ssh -o ControlMaster=no -o ControlPath=none -tt "$HOST" < "$F/in" > "$F/out" 2>&1 &
SSHPID=$!
exec 3> "$F/in"
send() { printf '%s\n' "$*" >&3; }
wait_for() { # wait_for TEXT SECONDS
    local i=0
    while ! grep -q -- "$1" "$F/out" 2> /dev/null; do
        sleep 1
        i=$((i + 1))
        [ $i -ge "$2" ] && return 1
    done
    return 0
}
send 'export PATH=/root/hostgraph/zig-out/bin:$PATH PS1="G# " HISTFILE=/root/.bash_history; stty -echo; echo READY'
wait_for READY 20 || { say "no shell"; cat "$F/out"; exit 1; }
send 'hostgraph begin'
sleep 2
say "== a process outside the session adds a table (a second SSH connection)"
if fresh "nft add table $OUTSIDE && nft add chain $OUTSIDE outside && nft add rule $OUTSIDE outside counter"; then
    say "  [ok] $OUTSIDE added"
else
    say "  [FAILED] could not add $OUTSIDE"
fi
send "$CMD"
sleep 4
send 'exit'
sleep 2
send 'TX=$(hostgraph list --json | python3 -c "import json,sys; print([t for t in json.load(sys.stdin) if t.get(\"kind\") != \"rollback\"][0][\"txid\"])"); echo "TX=$TX"; echo SESSION-DONE'
wait_for SESSION-DONE 30 || { say "the session did not end"; cat "$F/out"; }
send 'hostgraph show "$TX" --tree; echo SHOW-DONE'
wait_for SHOW-DONE 20

if [ "$REHEARSAL" = 1 ]; then
    say "== a new SSH connection from the driver (rehearsal: must work)"
    if fresh true 2> "$F/new1.err"; then say "  [ok] connected"; LOCK=1; else say "  [FAILED] $(head -n 1 "$F/new1.err")"; LOCK=0; fi
else
    say "== a new SSH connection from the driver (must fail)"
    if fresh true 2> "$F/new1.err"; then
        say "  [FAILED] a new connection worked: ufw did not cut SSH"
        LOCK=0
    else
        say "  [ok] refused: $(head -n 1 "$F/new1.err")"
        LOCK=1
    fi
fi

send 'hostgraph rollback "$TX"; echo "RB-EXIT=$?"'
wait_for RB-EXIT 120 || say "the rollback did not finish in 120 s"

say "== a new SSH connection from the driver (must work)"
OK=1
if fresh 'ufw status | head -1; find /etc/ufw -type f | LC_ALL=C sort | xargs sha256sum | diff -q /var/tmp/hg-goal-lockout/ufw-before.txt - && echo "/etc/ufw as before"'; then
    say "  [ok] connected"
    if fresh "nft list table $OUTSIDE" > "$F/outside.txt" 2>&1; then
        say "  [ok] $OUTSIDE, added outside the session, is still there"
    else
        say "  [FAILED] $OUTSIDE is gone: the rollback removed a change made outside the session"
        OK=0
    fi
else
    say "  [FAILED] still locked out (the safety net heals at 4 min)"
    OK=0
fi
send 'exit'
exec 3>&-
wait $SSHPID 2> /dev/null
say "== transcript of the first connection"
tr -d '\r' < "$F/out"
grep -q "RB-EXIT=0" "$F/out" || OK=0
if [ $OK = 1 ] && [ $LOCK = 1 ]; then
    fresh "nft delete table $OUTSIDE" && say "== $OUTSIDE removed"
    fresh 'sh -s remove lockout' < "$(dirname "$0")/../e2e/bootheal.sh" &&
    fresh 'systemctl stop hg-goal-heal.timer hg-goal-reboot.timer; rm -rf /var/tmp/hg-goal-lockout' && say "== safety net disarmed"
    say "lockout Goal: OK"
    rm -rf "$F"
    exit 0
fi
say "lockout Goal: FAILED (the safety net stays armed: heal at 4 min, reboot at 10 min, and at the next boot)"
exit 1
