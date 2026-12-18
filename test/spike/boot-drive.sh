#!/usr/bin/env bash
# Spike 1b from the driver (test/spike/boot-rollback.sh on the machine).
#
#   test/spike/boot-drive.sh ALIAS prepare plain|hang|split   session + spike units; nothing reboots
#   test/spike/boot-drive.sh ALIAS reboot               only after the maintainer's "go" for this
#                                                       run on this machine: reboot, wait, collect,
#                                                       put the machine back
#   test/spike/boot-drive.sh ALIAS disarm               no reboot after all: units removed, then restore
#
# Logs: test/spike/logs/<alias>-<UTC time>.log (not in git).
set -u
cd "$(dirname "$0")/../.."
HOST=${1:?usage: boot-drive.sh ALIAS prepare plain|hang|split | reboot | disarm}
STEP=${2:?usage: boot-drive.sh ALIAS prepare plain|hang|split | reboot | disarm}
mkdir -p test/spike/logs
LOG=test/spike/logs/$HOST-$(date -u +%Y%m%dT%H%M%SZ)-$STEP.log
r() { ssh -o ControlMaster=no -o ControlPath=none -o ConnectTimeout=8 -o BatchMode=yes "$HOST" "$@"; }
say() { printf '%s %s\n' "$(date -u +%H:%M:%S)" "$*"; }
{
case $STEP in
prepare)
    rsync -a --delete zig-out/bin/ "$HOST:/root/hostgraph/zig-out/bin/" &&
        rsync -a --delete --exclude '__pycache__' --exclude '/matrix/logs/' --exclude '/crash/logs/' --exclude '/spike/logs/' test/ "$HOST:/root/hostgraph/test/" || exit 1
    r "bash /root/hostgraph/test/spike/boot-rollback.sh prepare ${3:?plain|hang|split}"
    ;;
reboot)
    r 'test -e /var/tmp/hg-spike/1b/armed' || { say "not armed"; exit 1; }
    boot0=$(r 'cat /proc/sys/kernel/random/boot_id')
    say "reboot $HOST (boot $boot0)"; t0=$(date +%s)
    r 'systemctl reboot' 2>/dev/null
    sleep 20
    while :; do
        b=$(r 'cat /proc/sys/kernel/random/boot_id' 2>/dev/null)
        [ -n "$b" ] && [ "$b" != "$boot0" ] && break
        [ $(( $(date +%s) - t0 )) -gt 1200 ] && { say "no SSH after 20 min: console"; exit 1; }
        sleep 5
    done
    say "SSH back after $(( $(date +%s) - t0 )) s"
    # The late unit runs after multi-user.target; wait for its record.
    # (it removes late-boot-id when it is done, the split's late rollback included)
    for i in $(seq 120); do r 'test -e /var/tmp/hg-spike/1b/late-boot.txt && test ! -e /var/tmp/hg-spike/1b/late-boot-id' && break; sleep 5; done
    sleep 5
    r 'systemctl is-system-running --wait >/dev/null 2>&1; bash /root/hostgraph/test/spike/boot-rollback.sh collect'
    r 'bash /root/hostgraph/test/spike/boot-rollback.sh restore'
    ;;
disarm)
    r 'bash /root/hostgraph/test/spike/boot-rollback.sh disarm && bash /root/hostgraph/test/spike/boot-rollback.sh restore'
    ;;
*) echo "unknown step $STEP" >&2; exit 2 ;;
esac
} 2>&1 | tee "$LOG"
exit "${PIPESTATUS[0]}"
