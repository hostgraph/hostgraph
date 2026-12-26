# The file steps wait until every unit whose file goes, or that the session
# started, is down: inactive or failed, not on its way there
# (docs/rollback.md -> Units, items 1 and 4). By the binary (b) and by
# rollback.sh (s). Every program here notes when its configuration goes
# while it runs (`lost`); after each rollback no process of the units is left
# and no unit of them has failed.
# 1. An instance (hgt-dwn@1) of a template made in the session, pulled in by
#    Wants= of a wrapper, no PartOf=; the session names only the wrapper.
#    Also in another boot.
# 2. An instance with PartOf= and Before= its wrapper whose ExecStop= takes
#    2 s and then reads a file of the session: the stop command succeeds.
# 3. A oneshot service still in its ExecStart= ("activating"), started with
#    --no-block, and one in a restart loop.
# 4. A socket with Accept=yes and its template, both made in the session,
#    with an open connection: the connection answers after the rollback.
# timeout: 600
source "$E2E/lib.sh"
setup rb-units-down
[ "$(cat /proc/1/comm)" = systemd ] || skip "PID 1 is not systemd"
U=hgt-dwn
UD=/etc/systemd/system
PORT=2254
d_gone() {
    [ -n "${CONN:-}" ] && kill "$CONN" 2> /dev/null
    CONN=
    systemctl kill -s KILL "$U*" > /dev/null 2>&1 || true
    systemctl stop "$U*" > /dev/null 2>&1 || true
    rm -f "${UD:?}/${U:?}@.service" "${UD:?}/${U:?}.service" "${UD:?}/${U:?}-one.service" "${UD:?}/${U:?}-loop.service" "${UD:?}/${U:?}.socket"
    systemctl daemon-reload || true
    systemctl reset-failed "$U*" > /dev/null 2>&1 || true
    pkill -KILL -f "$E/prog" 2> /dev/null || true
    rm -f "${S:?}"/lost.* "${S:?}/stopped"
    rm -rf "${E:?}"
    return 0
}
CLEANUP_HOOK=d_gone
mkdir -p "$S/new"
# The program: runs, and notes it when its configuration is gone.
cat > "$S/new/prog" <<PROG
#!/bin/sh
while :; do
    [ -e $E/conf ] || echo "\$(date +%T.%N) \$1" > $S/lost.\$1
    sleep 0.05
done
PROG
chmod +x "$S/new/prog"
wrapper() { # LINES of [Unit]
    printf '[Unit]\nDescription=Hostgraph e2e wrapper\nWants=%s@1.service\n[Service]\nType=oneshot\nRemainAfterExit=yes\nExecStart=/bin/true\n' $U > "$S/new/$U.service"
}
template() { # UNIT-LINES SERVICE-LINES
    printf '[Unit]\nDescription=Hostgraph e2e instance\n%b[Service]\nExecStart=%s/prog %%i\n%b' "$1" "$E" "$2" > "$S/new/$U@.service"
}
start() { # FILES... -- SCRIPT: a session that installs them and runs it
    local f c="mkdir -p $E && cp $S/new/prog $E/prog && echo ok > $E/conf"
    while [ "$1" != -- ]; do c="$c && cp $S/new/$1 $UD/$1"; shift; done
    hg -- bash -c "$c && systemctl daemon-reload && $2" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "session failed"; }
    T=$(txdir)
    TX=$(basename "$T")
}
another_boot() { # the session's boot is not this one (faked, as rb-units does)
    python3 - "$T/meta.json" <<'PY'
import json, sys
p = sys.argv[1]; m = json.load(open(p))
m['host']['boot_id'] = '00000000-0000-0000-0000-000000000000'
json.dump(m, open(p, 'w'))
PY
    sed -i 's/^S_BOOT=.*/S_BOOT=00000000-0000-0000-0000-000000000000/' "$T/rollback.sh"
}
is() { [ "$(systemctl show -p ActiveState --value "$2")" = "$3" ] || die "$1: $2 is $(systemctl show -p ActiveState --value "$2"), wanted $3"; }
roll() { # CASE HOW
    local rc=0
    if [ $2 = b ]; then rb "$TX" > "$S/rb.out" 2>&1 || rc=$?; else sh "$T/rollback.sh" > "$S/rb.out" 2>&1 || rc=$?; fi
    [ $rc = 0 ] || bad "$1: exit $rc: $(tail -n 3 "$S/rb.out")"
    [ ! -e "$E" ] || bad "$1: left: $(find "$E" | paste -sd ' ')"
    ls $UD/$U* 2> /dev/null && bad "$1: a unit file is left"
    grep '^units: ' "$S/rb.out" | sed 's/^/    /'
}
down() { # CASE
    local x
    for x in "$S"/lost.*; do [ ! -e "$x" ] || bad "$1: its files went while it ran: $(cat "$x")"; done
    ! pgrep -af "$E/prog" || bad "$1: a process is left"
    x=$(systemctl list-units --all --plain --no-legend --full "$U*" | grep -v ' inactive ' || true)
    [ -z "$x" ] || bad "$1: units: $x"
}
says() { grep -qxF -- "$2" "$S/rb.out" || bad "$1: no line: $2"; }

for how in b s; do
    for boot in same another; do
        c="1$how, $boot boot"
        d_gone
        wrapper
        template "" ""
        start $U.service $U@.service -- "systemctl start $U"
        is "$c" $U@1.service active
        [ $boot = same ] || another_boot
        roll "$c" $how
        down "$c"
        says "$c" "units: stopped $U@1.service (its unit file goes)"
        echo "$c: done"
    done

    c="2$how"
    d_gone
    wrapper
    template "PartOf=$U.service\nBefore=$U.service\n" "ExecStop=/bin/sh -c 'sleep 2; grep -q ok $E/conf && echo yes > $S/stopped'\n"
    start $U.service $U@.service -- "systemctl start $U"
    is $c $U@1.service active
    roll $c $how
    down $c
    [ -e "$S/stopped" ] || bad "$c: the stop command failed"
    echo "$c: done"

    c="3$how"
    d_gone
    printf '[Service]\nType=oneshot\nTimeoutStartSec=infinity\nExecStart=%s/prog one\n' "$E" > "$S/new/$U-one.service"
    printf '[Unit]\nStartLimitIntervalSec=0\n[Service]\nExecStart=/bin/sh -c "timeout 0.2 %s/prog loop; exit 1"\nRestart=always\nRestartSec=60\n' "$E" > "$S/new/$U-loop.service"
    start $U-one.service $U-loop.service -- "systemctl start --no-block $U-one $U-loop"
    sleep 1
    is $c $U-one.service activating
    is $c $U-loop.service activating
    roll $c $how
    down $c
    echo "$c: done"

    c="4$how"
    d_gone
    printf '[Socket]\nListenStream=127.0.0.1:%s\nAccept=yes\n' $PORT > "$S/new/$U.socket"
    printf '[Unit]\nDescription=Hostgraph e2e connection\n[Service]\nExecStart=-/bin/sh -c "while read x; do echo alive $$x; done"\nStandardInput=socket\n' > "$S/new/$U@.service"
    start $U.socket $U@.service -- "systemctl start $U.socket"
    rm -f "${S:?}/go" "${S:?}/conn.out"
    python3 - $PORT "$S" <<'PY' &
import os, socket, sys, time
c = socket.create_connection(("127.0.0.1", int(sys.argv[1]))); f = c.makefile("rw"); s = sys.argv[2]
def ask(n):
    f.write(n + "\n"); f.flush(); print(f.readline().strip(), file=open(s + "/conn.out", "a"), flush=True)
ask("1")
while not os.path.exists(s + "/go"): time.sleep(0.05)
ask("2")
PY
    CONN=$!
    for _ in $(seq 50); do grep -qx 'alive 1' "$S/conn.out" 2> /dev/null && break; sleep 0.1; done
    grep -qx 'alive 1' "$S/conn.out" || die "$c: the connection does not answer"
    roll $c $how
    touch "$S/go"
    wait $CONN || true
    CONN=
    grep -qx 'alive 2' "$S/conn.out" || bad "$c: the rollback cut the connection"
    ! grep -E "^units: (stopped|stop) $U@" "$S/rb.out" || bad "$c: the connection's instance was stopped"
    ! ss -Hltn "sport = :$PORT" | grep . || bad "$c: the socket still listens"
    sleep 0.3
    down $c
    echo "$c: done"
done
no_bad
