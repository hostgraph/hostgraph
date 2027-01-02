# A `try` where something does not end (phase 3, no wait without a limit):
# 1. a mount the session wrote on stops answering (the session's own doing, as
#    a firewall rule that cuts an NFS server off). At the deadline everything
#    else goes back at once; the watcher tries again, and when the mount
#    answers the rollback is complete, exit 0 on record.
# 2. a health check that closes its output and runs on: its 10 s limit holds,
#    the rollback comes at the deadline.
# timeout: 300
source "$E2E/lib.sh"
setup try-silent-mount
[ "$(cat /proc/1/comm)" = systemd ] || skip "try needs systemd as PID 1"
source "$E2E/trynet.sh"
M=$S/mnt
P=
down() {
    tn_disarm || true
    [ -z "$P" ] || { kill -CONT "$P"; kill -9 "$P"; wait "$P" || true; } 2> /dev/null
    umount -l "$M" 2> /dev/null || true
    return 0
}
CLEANUP_HOOK=down
rolled() { grep '"type":"rolled_back"' "$STATE/tx/$TX/try.jsonl" | qgrep "\"exit_code\":$1"; }
T=("$HG_BIN" try --state-dir "$STATE" --risk-zone none --test-confirm-ms 5000)
# 1
mkdir "$M"
setsid python3 "$E2E/fusefs.py" --root "$M" 2> "$S/fuse.err" &
P=$!
tn_wait 5 "no FUSE mount" mountpoint -q "$M"
echo old > "$S/conf"
"${T[@]}" --checks none -- sh -c "chmod 600 $M/a; echo new > $S/conf; kill -STOP $P" > "$S/out" 2>&1 || true
TX=$(hg_newtx)
tn_wait 40 "conf is not back while the mount is silent" grep -qx old "$S/conf"
[ -e "/var/lib/hostgraph/armed/$TX" ] || [ -e "$STATE/tx/$TX/decision" ] || die "the try has ended"
kill -CONT "$P"
tn_wait 90 "the rollback was not finished when the mount answered: $(cat "$STATE/tx/$TX/try.jsonl")" rolled 0
[ "$(stat -c %a "$M/a")" = 644 ] || die "the file on the mount is not back"
# 2
echo old > "$S/conf"
mkfifo "$S/fifo"
"${T[@]}" --checks none --check "exec > /dev/null 2>&1; [ -e $S/go ] || exit 0; cat $S/fifo" -- sh -c "echo new > $S/conf; : > $S/go" > "$S/out" 2>&1 || true
TX=$(hg_newtx)
tn_wait 40 "conf is not back with a check that does not end" grep -qx old "$S/conf"
tn_wait 20 "not recorded: $(ls "$STATE/tx"; cat "$S/out")" rolled 0
