# `confirm` on a virtual console (phase 3 step 5, D15): on /dev/tty63
# (openvt, its child reparented away from the runner's SSH login, so no
# sshd is above it) `confirm` is refused ("a console login, not SSH");
# `--from-any` accepts it and records kind `console`. SKIP where the
# machine has no virtual console.
# timeout: 300
source "$E2E/lib.sh"
setup try-confirm-console
[ "$(cat /proc/1/comm)" = systemd ] || skip "try needs systemd as PID 1"
command -v openvt > /dev/null || skip "no openvt"
[ -c /dev/tty63 ] || skip "no /dev/tty63"
CLEANUP_HOOK='for m in /var/lib/hostgraph/armed/*; do grep -q "^state_dir=$STATE\$" "$m" 2> /dev/null && { systemctl stop "hostgraph-try-$(basename "$m" | tail -c 7).service"; rm -f "$m"; }; done; true'
F=$E/f
waitfor() { local secs=$1 what=$2 i=0; shift 2; until "$@"; do i=$((i + 1)); [ $i -lt $((secs * 10)) ] || die "$what"; sleep 0.1; done; }
# CMD starts only when openvt has exited: until then the runner's SSH login
# is above it, and `confirm` rightly says so.
onvt() { # OUT CMD: CMD on tty63, its output in OUT, its exit code in OUT.rc
    rm -f "$1" "$1.rc"
    openvt -c 63 -f -- sh -c "while [ \"\$(cat /proc/\$PPID/comm 2> /dev/null)\" = openvt ]; do sleep 0.05; done; $2 > $1 2>&1; echo \$? > $1.rc" 2> "$S/openvt.err" || {
        grep -qi "console\|vt" "$S/openvt.err" && skip "openvt: $(cat "$S/openvt.err")"
        die "openvt: $(cat "$S/openvt.err")"
    }
    waitfor 30 "no result from tty63" test -s "$1.rc"
}

echo orig > "$F"
# No SSH login above the try either (setsid, reparented): its watcher
# touches no connection of the runner's.
setsid -f "$HG_BIN" try --checks none --state-dir "$STATE" --test-confirm-ms 60000 -- sh -c "echo new > $F" < /dev/null > "$S/try.out" 2>&1
waitfor 20 "no change" grep -qx new "$F"
TX=$(ls -t "$STATE/tx" | head -n 1)
waitfor 20 "no clock" grep -q '"type":"clock"' "$STATE/tx/$TX/try.jsonl"

onvt "$S/c1.out" "$HG_BIN confirm --state-dir $STATE $TX"
[ "$(cat "$S/c1.out.rc")" != 0 ] && grep -qx "hostgraph: this is a console login, not SSH: it proves nothing about remote access (--from-any accepts it)" "$S/c1.out" || { cat "$S/c1.out"; die "confirm on tty63 not refused ($(cat "$S/c1.out.rc"))"; }
[ ! -e "$STATE/tx/$TX/decision" ] || die "decided by the refused confirm"
echo "tty63: refused"

onvt "$S/c2.out" "$HG_BIN confirm --state-dir $STATE --from-any $TX"
[ "$(cat "$S/c2.out.rc")" = 0 ] || { cat "$S/c2.out"; die "confirm --from-any on tty63 refused"; }
grep '"type":"confirmed"' "$STATE/tx/$TX/try.jsonl" | grep -q '"kind":"console"' || die "record: $(grep confirmed "$STATE/tx/$TX/try.jsonl")"
[ "$(cat "$F")" = new ] || die "the file changed"
echo "tty63 with --from-any: confirmed, kind console"
echo "try-confirm-console: ok"
