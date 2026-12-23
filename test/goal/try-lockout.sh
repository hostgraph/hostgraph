#!/usr/bin/env bash
# The 3a Goal (docs/phases/phase-3.md -> step 8), run from the driver
# against one test machine over SSH. One run per call:
#
#   expire   a shell `try --confirm 3m`: ufw without a rule for SSH, `exit`.
#            New connections fail, and work again after the deadline.
#   confirm  the same with SSH allowed: confirmed from a new connection; the
#            state stays past the deadline. Then a rollback by hand. (Nothing
#            is cut: a login that cannot get in cannot confirm.)
#   reboot   as expire, then `systemctl reboot` inside the window: the boot
#            units roll back.
#   silent   `iptables -P INPUT DROP` in the shell: the driver's own
#            connection is cut without a word; --idle 5m as the last signal.
#
# Every run is behind test/goal/healnet.sh: it fires 5 min after the run's
# own latest deadline (and 5 min later once more, with a reboot), survives a
# power cycle, and a run in which it fired has failed. The run ends with a
# new connection, the firewall's files and rules as before, and `list`.
#
# expire, reboot and silent cut SSH: only at a time agreed with the
# maintainer, one go per run and machine. So the call names both again:
#
#     GO="hg-deb13 expire" test/goal/try-lockout.sh hg-deb13 expire
#     GO="hg-u24@5.15 reboot" test/goal/try-lockout.sh hg-u24@5.15 reboot
#
# ALIAS@KERNEL: the machine must already run it (test/matrix/boot-kernel.sh);
# in `reboot` the crash test's guard keeps every boot on it. REHEARSAL=1
# changes a file instead of the firewall: nothing is cut (`reboot` still
# reboots, `silent` waits for the idle limit). The binaries are those
# test/remote.sh put on the machine.
set -u
TARGET=${1:-} RUN=${2:-}
usage() { echo "usage: GO=\"ALIAS RUN\" test/goal/try-lockout.sh ALIAS[@KERNEL] expire|confirm|reboot|silent" >&2; exit 2; }
case $RUN in expire | confirm | reboot | silent) ;; *) usage ;; esac
[ "${GO:-}" = "$TARGET $RUN" ] || { echo "try-lockout: not started: GO must be \"$TARGET $RUN\" (the maintainer's go for this run on this machine)" >&2; usage; }
REHEARSAL=${REHEARSAL:-0}
HOST=${TARGET%@*} KERNEL=
[ "$HOST" = "$TARGET" ] || KERNEL=${TARGET#*@}
HERE=$(cd "$(dirname "$0")" && pwd)
W=/var/tmp/hg-goal-try
R=/root/hostgraph
HG=$R/zig-out/bin/hostgraph
RF=/etc/hostgraph-test/goal-try   # the rehearsal's file
DUR=180 IDLE=300 MARGIN=300 SETUP=60
# The first connection may be gone (a reboot, a cut): writing to it must not
# end the script before it has reported and disarmed.
trap '' PIPE
OK=1 ARMED= SSHPID= F=$(mktemp -d)

# No connection sharing; a connection that is cut later ends by itself.
fresh() { ssh -o ControlMaster=no -o ControlPath=none -o ConnectTimeout=5 -o ServerAliveInterval=5 -o ServerAliveCountMax=3 -o BatchMode=yes "$HOST" "$@"; }
now() { date -u +%H:%M:%S; }
say() { printf '%s  %s\n' "$(now)" "$*"; }
good() { say "  [ok] $*"; }
bad() { say "  [FAILED] $*"; OK=0; }
finish() {
    [ -z "$SSHPID" ] || { exec 3>&-; kill "$SSHPID" 2> /dev/null; wait "$SSHPID" 2> /dev/null; }
    if [ -n "$ARMED" ]; then
        say "THE SAFETY NET STAYS ARMED on $HOST: it heals at $NET_AT UTC, heals and reboots 5 min later."
        say "No SSH 10 min after $NET_AT UTC: reboot the machine from the provider's panel (step 8 in docs/phases/phase-3.md)."
        say "Once SSH is back and looked at: ssh $HOST sh $R/test/goal/healnet.sh disarm $W"
    fi
    if [ $OK = 1 ]; then say "3a Goal, $TARGET, $RUN$([ "$REHEARSAL" = 1 ] && echo ' (rehearsal)'): OK"; rm -rf "$F"; exit 0; fi
    say "3a Goal, $TARGET, $RUN: FAILED (the first connection's output: $F/out)"
    exit 1
}
stop() { bad "$*"; finish; }

# --- Before: only reads.
say "== $TARGET: $RUN$([ "$REHEARSAL" = 1 ] && echo ' (rehearsal: nothing is cut)')"
fresh "HG=$HG W=$W KERNEL=$KERNEL RUN=$RUN bash -s" > "$F/pre" 2>&1 <<'EOS' || { cat "$F/pre"; stop "not started: the machine is not in a known state"; }
no() { echo "NOT READY: $*"; exit 1; }
echo "kernel $(uname -r); $($HG --version); sha256 $(sha256sum $HG | cut -c1-16)" || no "no $HG"
[ -z "$KERNEL" ] || case $(uname -r) in $KERNEL*) ;; *) no "wants kernel $KERNEL" ;; esac
[ "$(cat /proc/1/comm)" = systemd ] || no "no systemd"
for t in ufw nft iptables python3; do command -v $t > /dev/null || no "no $t"; done
[ ! -e $W ] || no "$W exists: an earlier run"
ls /etc/systemd/system/hg-goal-net* 2> /dev/null | grep -q . && no "an earlier safety net is installed"
for d in armed pending; do [ -z "$(ls -A /var/lib/hostgraph/$d 2> /dev/null)" ] || no "/var/lib/hostgraph/$d is not empty"; done
[ -z "$(systemctl list-units --failed --plain --no-legend)" ] || no "failed units: $(systemctl list-units --failed --plain --no-legend)"
ufw status | head -n 1 | grep -qx 'Status: inactive' || no "ufw is active"
case $SSH_CONNECTION in *:*) [ $RUN != silent ] || no "SSH comes over IPv6: iptables -P INPUT DROP would not cut it" ;; esac
ufw show added | grep -E '^ufw allow 22/tcp( |$)' || echo "no ufw rule for SSH"
echo "boot $(cat /proc/sys/kernel/random/boot_id)"
EOS
cat "$F/pre"
BOOT0=$(sed -n 's/^boot //p' "$F/pre")

DEL=
grep -q '^ufw allow 22/tcp' "$F/pre" && DEL='ufw delete allow 22/tcp && '
case $RUN in
expire | reboot) CMD="${DEL}ufw default deny incoming && ufw --force enable    # no rule for SSH" ;;
confirm) CMD='ufw allow 22/tcp && ufw default deny incoming && ufw --force enable' ;;
silent) CMD='iptables -P INPUT DROP    # no rule for established connections' ;;
esac
[ "$REHEARSAL" = 0 ] || CMD="mkdir -p ${RF%/*} && date > $RF    # rehearsal"

# --- The net, outside and before the session.
LATEST=$DUR
[ $RUN != silent ] || LATEST=$((IDLE + DUR))
fresh "mkdir -p $R/test/goal && cat > $R/test/goal/healnet.sh" < "$HERE/healnet.sh" || stop "cannot copy healnet.sh"
AT=$(fresh "echo \$((\$(date +%s) + $((SETUP + LATEST + MARGIN))))") || stop "no clock"
NET_AT=$(fresh "date -u -d @$AT +%H:%M:%S")
ARMED=1
fresh "sh $R/test/goal/healnet.sh arm $W $AT" || stop "cannot arm the safety net"
fresh "find /etc/ufw /etc/default/ufw -type f | LC_ALL=C sort | xargs sha256sum > $W/ufw-before.txt" || stop "cannot hash the firewall's files"
if [ $RUN = reboot ] && [ -n "$KERNEL" ]; then
    ENTRY=$("$HERE/../matrix/boot-kernel.sh" "$HOST" "$KERNEL" --entry) || stop "no GRUB entry for $KERNEL"
    fresh "bash $R/test/crash/node.sh guard on '$ENTRY' && bash $R/test/crash/node.sh guard iter" || stop "cannot keep the boots on $KERNEL"
    "$HERE/../matrix/boot-kernel.sh" "$HOST" "$KERNEL" --arm-only || stop "cannot arm $KERNEL for the next boot"
fi

# --- The session, over one connection fed by a FIFO.
mkfifo "$F/in"
ssh -o ControlMaster=no -o ControlPath=none -tt "$HOST" < "$F/in" > "$F/out" 2>&1 &
SSHPID=$!
exec 3> "$F/in"
send() { printf '%s\n' "$*" >&3 2> /dev/null || say "(the first connection is gone)"; }
wait_for() { # TEXT SECONDS
    local i=0
    until grep -q -- "$1" "$F/out" 2> /dev/null; do
        sleep 1; i=$((i + 1)); [ $i -lt "$2" ] || return 1
    done
}
send "PS1='G# ' HISTFILE=/dev/null; stty -echo; echo REA''DY"
wait_for READY 20 || stop "no shell"
IDLEOPT=
[ $RUN != silent ] || IDLEOPT=" --idle 5m"
say "== first connection: hostgraph try --confirm 3m$IDLEOPT"
send "$HG try --confirm 3m$IDLEOPT"
wait_for 'started (short id' 40 || stop "the try did not start: $(tail -n 3 "$F/out")"
TX=$(tr -d '\r' < "$F/out" | sed -n 's/^hostgraph: session \([^ ]*\) started.*/\1/p' | head -n 1)
sleep 1
say "== in the session: $CMD"
T_CMD=$(date +%s)
send "$CMD"
sleep 5
if [ $RUN != silent ]; then
    send exit
    wait_for 'or it is rolled back' 40 || bad "the session's end was not seen: $(tail -n 3 "$F/out")"
fi

# What the machine says, in one connection: nothing if it cannot be reached.
state() {
    fresh "T=/var/lib/hostgraph/tx/$TX/try.jsonl; echo \"boot \$(cat /proc/sys/kernel/random/boot_id)\"; grep -q '\"type\":\"rolled_back\"' \$T && echo rolled_back
        [ -z \"\$(ls -A /var/lib/hostgraph/armed /var/lib/hostgraph/pending 2> /dev/null | grep '^2')\" ] && echo no_marker; [ -s $W/fired ] && echo fired; echo end" 2> "$F/err" > "$F/state" && grep -qx end "$F/state"
}
CUT=1
[ "$REHEARSAL" = 0 ] && [ $RUN != confirm ] || CUT=0

say "== a new connection from the driver (must $([ $CUT = 1 ] && echo fail || echo work))"
if fresh true 2> "$F/err"; then UP=1; else UP=0; fi
if [ $UP != $CUT ]; then good "$([ $UP = 1 ] && echo connected || echo "refused: $(head -n 1 "$F/err")")"
else bad "$([ $UP = 1 ] && echo "it worked: SSH was not cut" || echo "$(head -n 1 "$F/err")")"; fi

if [ $RUN = confirm ]; then
    fresh "$HG confirm $TX" || bad "confirm: exit $?"
    say "== past the deadline: the state must stay"
    sleep $((T_CMD + DUR + 90 - $(date +%s)))
    fresh "$HG list | head -n 5; grep -q '\"type\":\"rolled_back\"' /var/lib/hostgraph/tx/$TX/try.jsonl && exit 1; grep -q '^kind=confirmed' /var/lib/hostgraph/tx/$TX/decision" && good "confirmed, not rolled back" || bad "not confirmed, or rolled back"
    [ "$REHEARSAL" = 1 ] || { fresh "ufw status | grep -qx 'Status: active'" && good "ufw is still active" || bad "ufw is not active any more"; }
    say "== the rollback by hand"
    fresh "$HG rollback $TX" || bad "rollback: exit $?"
else
    if [ $RUN = reboot ]; then say "== systemctl reboot over the first connection, inside the window"; send 'systemctl reboot'; fi
    LIMIT=$((AT + 600)) LAST=$UP BACK= DONE=
    [ $CUT = 1 ] || BACK=$(date +%s)
    while [ "$(date +%s)" -lt $LIMIT ]; do
        if state; then UP=1; else UP=0; fi
        if [ $UP != "$LAST" ]; then
            say "  $([ $UP = 1 ] && echo "SSH works" || echo "SSH does not work: $(head -n 1 "$F/err")") ($(($(date +%s) - T_CMD)) s after the command)"
            [ $UP = 0 ] || [ -n "$BACK" ] || BACK=$(date +%s)
            LAST=$UP
        fi
        if [ $UP = 1 ]; then
            ! grep -qx fired "$F/state" || { bad "the safety net fired"; break; }
            if grep -qx rolled_back "$F/state" && grep -qx no_marker "$F/state"; then
                [ $RUN != reboot ] || ! grep -qx "boot $BOOT0" "$F/state" && { DONE=1; break; }
            fi
        fi
        sleep 5
    done
    [ -n "$DONE" ] || bad "no finished rollback seen"
    [ -z "$BACK" ] || [ $CUT = 0 ] || say "== SSH was cut for about $((BACK - T_CMD)) s"
fi

# --- The end: one new connection looks at everything.
say "== the machine now"
fresh "HG=$HG W=$W TX=$TX RUN=$RUN REHEARSAL=$REHEARSAL RF=$RF bash -s" > "$F/end" 2>&1 <<'EOS'
rc=0
no() { echo "[FAILED] $*"; rc=1; }
T=/var/lib/hostgraph/tx/$TX
find /etc/ufw /etc/default/ufw -type f | LC_ALL=C sort | xargs sha256sum | diff $W/ufw-before.txt - && echo "the firewall's files are as before" || no "the firewall's files differ"
ufw status | head -n 1 | grep -x 'Status: inactive' || no "ufw is active"
iptables -S INPUT | grep -qx -- '-P INPUT ACCEPT' || no "INPUT: $(iptables -S INPUT | head -n 1)"
# After a reboot the rules are the boot's own; else as before the run.
nft -s list ruleset | diff $W/nft - > $W/nft.diff && echo "nft ruleset as before" || { [ $RUN = reboot ] && echo "nft ruleset (another boot): $(wc -l < $W/nft.diff) lines differ" || { cat $W/nft.diff; no "the nft ruleset differs"; }; }
[ ! -e $RF ] || no "$RF is still there"
[ ! -s $W/fired ] && echo "the safety net did not fire" || no "the safety net fired: $(cat $W/fired)"
for d in armed pending; do [ -z "$(ls -A /var/lib/hostgraph/$d 2> /dev/null)" ] || no "/var/lib/hostgraph/$d is not empty"; done
[ -z "$(systemctl list-units --failed --plain --no-legend)" ] || no "failed units: $(systemctl list-units --failed --plain --no-legend)"
echo "kernel $(uname -r)"
cat $T/decision
want=expired; [ $RUN != confirm ] || want=confirmed
grep -qx "kind=$want" $T/decision || no "the decision is not $want"
[ $RUN != reboot ] || grep -qx 'by=recover (boot)' $T/decision || no "not decided at boot"
[ $RUN != silent ] || grep '"type":"loss"' $T/try.jsonl || no "no loss signal"
grep -v '"type":"check"' $T/try.jsonl
$HG list | head -n 6
$HG show $TX
exit $rc
EOS
[ $? = 0 ] || OK=0
cat "$F/end"
grep -q "the safety net did not fire" "$F/end" || OK=0
if [ $RUN != silent ]; then send 'exit'; sleep 1; fi
say "== transcript of the first connection"
tr -d '\r' < "$F/out"
if [ $RUN = reboot ] && [ -n "$KERNEL" ]; then
    fresh "bash $R/test/crash/node.sh guard off" && "$HERE/../matrix/boot-kernel.sh" "$HOST" default --arm-only || bad "the boots' guard is still on"
fi
if [ $OK = 1 ]; then
    fresh "sh $R/test/goal/healnet.sh disarm $W && rmdir ${RF%/*}/goal-try 2> /dev/null; ls /etc/systemd/system/hg-goal-net* $W 2> /dev/null | grep -q . && exit 1; exit 0" && ARMED= && say "== safety net disarmed" || bad "the safety net is not disarmed"
fi
finish
