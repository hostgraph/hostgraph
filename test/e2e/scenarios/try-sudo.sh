# `try`, `confirm` and `begin` through sudo, by an ordinary user's SSH login
# (phase 3 step 9a), in a network namespace (trynet.sh). sudo-rs keeps its own
# terminal open when the login's goes and only sends SIGHUP to the
# supervisor, which passes it on to the session's root.
#   a  the connection closed, the shell at its prompt: the `exit` clock
#      within 5 s, the rollback at the deadline
#   b  the same with a command running in the shell
#   c  the same with `try -- CMD`
#   d  a silent cut: keepalive on the login socket, found through sudo's
#      processes, starts a `loss` clock
#   e  `confirm`: the login that ran the try is refused, a new one confirms
#   f, g  `begin`, at its prompt and with a command running: the session
#      ends as `hangup`, its record complete
# The user and the sudoers file are the scenario's own: made before the first
# session, removed at the end, also on failure.
# timeout: 600
source "$E2E/lib.sh"
setup try-sudo
[ "$(cat /proc/1/comm)" = systemd ] || skip "try needs systemd as PID 1"
command -v sudo > /dev/null || skip "no sudo"
source "$E2E/trynet.sh"
U=hgu-sudo
SUDOERS=/etc/sudoers.d/hostgraph-test
! id "$U" > /dev/null 2>&1 || die "user $U exists before the test"
[ ! -e "$SUDOERS" ] || die "$SUDOERS exists before the test"
mkdir -p "$S/accounts" "$S/home"
for f in passwd group shadow gshadow passwd- group- shadow- gshadow- subuid subgid subuid- subgid-; do
    [ -e "/etc/$f" ] && cp -a "/etc/$f" "$S/accounts/$f"
done
user_gone() {
    local uid i f
    rm -f "$SUDOERS"
    if uid=$(id -u "$U" 2> /dev/null); then
        # The login's systemd --user would stay 10 s.
        loginctl terminate-user "$uid" 2> /dev/null
        for i in $(seq 100); do pgrep -u "$uid" > /dev/null || break; sleep 0.1; done
        pkill -9 -u "$uid" 2> /dev/null
        systemctl stop "user@$uid.service" "user-runtime-dir@$uid.service" 2> /dev/null
    fi
    for f in passwd group shadow gshadow passwd- group- shadow- gshadow- subuid subgid subuid- subgid-; do
        if [ -e "$S/accounts/$f" ]; then cat "$S/accounts/$f" > "/etc/$f"; else rm -f "/etc/$f"; fi
    done
}
CLEANUP_HOOK='pkill -f "^sleep 33[0-9]$"; tn_disarm; tn_down; user_gone'
useradd -M -d "$S/home" -s /bin/bash "$U"
chown "$U" "$S/home"
echo "$U ALL=(ALL:ALL) NOPASSWD: ALL" > "$SUDOERS"
chmod 440 "$SUDOERS"
for f in a b c d e; do echo orig > "$E/$f"; done
echo orig > "$S/f"; echo orig > "$S/g"
tn_up 41
chmod 644 "$TN_DIR/authorized_keys"
TN_USER=$U
[ "$(tn_ssh sudo -n id -u)" = 0 ] || die "sudo for $U does not work"
echo "REPORT: sudo is $(readlink -f "$(command -v sudo)"): $(sudo -V | head -n 1)"

bad() { echo "BAD: $*"; echo "$*" >> "$S/bad"; }
SUDO_TRY="sudo -n $TN_TRY --state-dir $STATE --test-confirm-ms 6000"
has() { grep -q "$1" "$STATE/tx/$TX/$2" 2> /dev/null; }
within() { # SECS CMD...
    local i=0 n=$(($1 * 10)); shift
    until "$@"; do i=$((i + 1)); [ $i -lt $n ] || return 1; sleep 0.1; done
}
over() { # the leg's session gone, whatever became of it
    tn_kill "$L"
    kill -HUP "$ROOT" 2> /dev/null || true
    pkill -f "^sleep 33[0-9]$" || true
    within 20 test ! -e "/sys/fs/cgroup/hostgraph/$TX" || bad "$L: the session does not end"
}
opened() { # LEG CMD: a session is up and has changed $E/LEG
    L=$1
    TN_PREV=$(tn_newtx)
    tn_bg_tty "$L" "$2"
    case $2 in
        *" try "*) tn_wait 20 "$L: no watcher" tn_watching ;;
        *) tn_wait 20 "$L: no session" eval '[ "$(tn_newtx)" != "$TN_PREV" ]' ;;
    esac
    TX=$(tn_newtx); ROOT=$(tn_root "$TX")
}
tree() { # the processes from the root up to the login
    local p=$1 out=
    while [ "$p" -gt 1 ]; do out="$out $(cat "/proc/$p/comm")"; p=$(awk '/^PPid/ {print $2}' "/proc/$p/status"); done
    echo "$out"
}

closed() { # LEG CMD LINE: the connection closed under a try
    local t0 src sig start dl
    opened "$1" "$2"
    if [ -n "$3" ]; then tn_in "$L" "echo new > $E/$L$4"; fi
    tn_wait 10 "$L: no change" grep -qx new "$E/$L"
    sleep 1
    echo "$L: root and up:$(tree "$ROOT")"
    t0=$(tn_boot_ns)
    kill "$(cat "$TN_DIR/$L.pid")"
    if ! within 5 has '"type":"clock"' try.jsonl; then
        bad "$L: no clock 5 s after the connection was closed; the root $(kill -0 "$ROOT" 2> /dev/null && echo runs || echo is gone)"
        over; tn_disarm; return
    fi
    read -r src sig start dl < <(tn_clock "$TX")
    [ "$src" = exit ] || bad "$L: the clock's source is $src"
    echo "REPORT: $L: the $src clock $(((start - t0) / 1000000)) ms after the close, $(((dl - start) / 1000000)) ms long"
    tn_until_boot $((dl - 1500000000))
    [ "$(tn_rec "$TX" rolled_back)" = 0 ] && [ "$(cat "$E/$L")" = new ] || bad "$L: rolled back before the deadline"
    within 60 has '"type":"rolled_back"' try.jsonl || bad "$L: not rolled back"
    [ "$(cat "$E/$L")" = orig ] || bad "$L: the file is not back"
    over; tn_disarm
}
# Its file is outside the risk zone: a session at the same time (d's) would
# record a change in /etc as `external`.
begun() { # LEG LINE: the connection closed under a `begin`
    opened "$1" "sudo -n $HG_BIN begin --state-dir $STATE"
    tn_in "$L" "echo new > $S/$L$2"
    tn_wait 10 "$L: no change" grep -qx new "$S/$L"
    sleep 1
    kill "$(cat "$TN_DIR/$L.pid")"
    if within 15 has '"status":"finished"' meta.json; then
        python3 - "$STATE/tx/$TX" "$S/$L" <<'PY' || bad "$L: the record"
import json, sys
m = json.load(open(sys.argv[1] + '/meta.json'))
ev = [json.loads(l) for l in open(sys.argv[1] + '/events.jsonl')]
of = lambda op: [e for e in ev if e['op'] == op and e.get('path') == sys.argv[2]]
print('end_reason', m['end_reason'], 'exit_code', m['exit_code'], 'user', m.get('user'))
assert m['end_reason'] == 'hangup', m['end_reason']
assert of('truncate') or of('write'), 'the change is not in the log'
assert of('final'), 'no final event'
assert [e['seq'] for e in ev] == list(range(len(ev))), 'the log has gaps'
PY
        within 10 test -e "$STATE/tx/$TX/rollback.sh" || bad "$L: no rollback.sh"
    else
        bad "$L: the session still runs 15 s after the connection was closed"
    fi
    over
}
closed a "$SUDO_TRY" shell ""
closed b "$SUDO_TRY" shell "; sleep 331"
closed c "$SUDO_TRY -- sh -c 'echo new > $E/c; sleep 332; true'" "" ""

if tn_netem_ok; then
    opened d "$SUDO_TRY"
    tn_in d "echo new > $E/d"
    tn_wait 10 "d: no change" grep -qx new "$E/d"
    sleep 5 # the client's keystroke chaff (try-silent)
    t0=$(tn_boot_ns)
    tn_cut d
    # Meanwhile the `begin` legs: their own sessions and connections.
    dtx=$TX; droot=$ROOT
    begun f ""
    begun g "; sleep 333"
    L=d; TX=$dtx; ROOT=$droot
    if within 75 has '"type":"clock"' try.jsonl; then
        read -r src sig start dl < <(tn_clock "$TX")
        [ "$src $sig" = "loss keepalive" ] || bad "d: the clock started by $src $sig"
        echo "REPORT: d: the $src clock by $sig $(((start - t0) / 1000000)) ms after the cut"
        within 60 has '"type":"rolled_back"' try.jsonl || bad "d: not rolled back"
        [ "$(cat "$E/d")" = orig ] || bad "d: the file is not back"
    else
        bad "d: no clock 75 s after the cut"
    fi
    tn_heal
    over; tn_disarm
else
    echo "REPORT: d: not run, no sch_netem"
    begun f ""
    begun g "; sleep 333"
fi

L=e
CF="sudo -n $HG_BIN confirm --state-dir $STATE"
rc=0
tn_ssh_opts -tt -- "${SUDO_TRY/ms 6000/ms 20000} -- sh -c 'echo new > $E/e'; $CF" > "$S/e1" 2>&1 < /dev/null || rc=$?
cat "$S/e1"
TX=$(tn_newtx)
[ $rc = 2 ] && grep -q "this is the SSH connection that ran the try" "$S/e1" || bad "e: confirm from the try's own login: exit $rc"
[ ! -e "$STATE/tx/$TX/decision" ] || bad "e: decided by the refused confirm"
rc=0; tn_ssh_opts -tt -- "$CF $TX" > "$S/e2" 2>&1 < /dev/null || rc=$?
cat "$S/e2"
[ $rc = 0 ] && has '"type":"confirmed".*"kind":"new"' try.jsonl || bad "e: confirm from a new login: exit $rc"
[ "$(cat "$E/e")" = new ] && [ ! -e "/var/lib/hostgraph/armed/$TX" ] || bad "e: confirmed, but not kept"

[ ! -e "$S/bad" ] || die "$(wc -l < "$S/bad") wrong: $(tr '\n' ';' < "$S/bad")"
echo "try-sudo: ok"
