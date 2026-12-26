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
# 5. A start that is only queued: B has After= A, A is still starting, both
#    started with --no-block; both new, A from before, both from before.
# 6. A service the session installed and did not start, and an instance of
#    its template; somebody starts them after the session.
# 7. A service with its socket (Accept=no) and clients that connect all the
#    time: the socket is stopped first, so nothing starts the service again.
# 8. A unit file an earlier rollback left (a conflict), the unit started by
#    hand after it: the rollback that removes the file stops it.
# 9. A new unit that starts another new one when it stops (OnSuccess=), or
#    whenever it is down (Upholds=), and is stopped after it.
# timeout: 600
source "$E2E/lib.sh"
setup rb-units-down
[ "$(cat /proc/1/comm)" = systemd ] || skip "PID 1 is not systemd"
U=hgt-dwn
UD=/etc/systemd/system
PORT=2254
d_gone() {
    [ -n "${CONN:-}" ] && kill "$CONN" 2> /dev/null
    CONN= KEEP=
    systemctl kill -s KILL "$U*" > /dev/null 2>&1 || true
    systemctl stop "$U*" > /dev/null 2>&1 || true
    rm -f "${UD:?}/${U:?}@.service" "${UD:?}/${U:?}.service" "${UD:?}/${U:?}-one.service" "${UD:?}/${U:?}-loop.service" "${UD:?}/${U:?}.socket" "${UD:?}/${U:?}-a.service" "${UD:?}/${U:?}-b.service"
    systemctl daemon-reload || true
    systemctl reset-failed "$U*" > /dev/null 2>&1 || true
    pkill -KILL -f "$E/prog" 2> /dev/null || true
    rm -f "${S:?}"/lost.* "${S:?}/stopped" "${S:?}/starts"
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
roll() { # CASE HOW [OPTION]
    local rc=0
    if [ $2 = b ]; then rb "$TX" ${3:-} > "$S/rb.out" 2>&1 || rc=$?; else sh "$T/rollback.sh" ${3:-} > "$S/rb.out" 2>&1 || rc=$?; fi
    [ $rc = 0 ] || bad "$1: exit $rc: $(tail -n 3 "$S/rb.out")"
    [ ! -e "$E" ] || bad "$1: left: $(find "$E" | paste -sd ' ')"
    [ "$(cd $UD && ls -d $U* 2> /dev/null | paste -sd ' ')" = "$KEEP" ] || bad "$1: unit files: $(ls $UD/$U*)"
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

    for v in "both new" "A from before" "both from before"; do
        c="5$how, $v"
        d_gone
        printf '[Service]\nType=oneshot\nTimeoutStartSec=infinity\nExecStart=/bin/sleep infinity\n' > "$S/new/$U-a.service"
        printf '[Unit]\nAfter=%s-a.service\n[Service]\nExecStart=%s\n' $U "$E/prog b" > "$S/new/$U-b.service"
        [ "$v" = "both from before" ] && sed -i 's|^ExecStart=.*|ExecStart=/bin/sleep infinity|' "$S/new/$U-b.service"
        case $v in
        "both new") new="$U-a.service $U-b.service" ;;
        "A from before") new=$U-b.service KEEP=$U-a.service ;;
        *) new='' KEEP="$U-a.service $U-b.service" ;;
        esac
        for f in $KEEP; do cp "$S/new/$f" $UD/; done
        systemctl daemon-reload
        start $new -- "systemctl start --no-block $U-a $U-b"
        is "$c" $U-a.service activating
        is "$c" $U-b.service inactive
        [ -n "$(systemctl show -p Job --value $U-b.service)" ] || die "$c: B's start is not queued"
        roll "$c" $how
        sleep 0.5
        down "$c"
        [ -z "$(systemctl show -p Job --value $U-b.service)" ] || bad "$c: B's start is still queued"
        echo "$c: done"
    done

    c="6$how"
    d_gone
    printf '[Service]\nExecStart=%s/prog one\n' "$E" > "$S/new/$U-one.service"
    template "" ""
    start $U-one.service $U@.service -- true
    if [ $how = b ]; then rb "$TX" --dry-run; else sh "$T/rollback.sh" --dry-run; fi > "$S/dry.out" 2>&1 || bad "$c: dry run: exit $?"
    ! grep 'units: stop ' "$S/dry.out" || bad "$c: the dry run stops a unit that is down"
    systemctl start $U-one.service $U@2.service
    if [ $how = b ]; then rb "$TX" --dry-run; else sh "$T/rollback.sh" --dry-run; fi > "$S/dry.out" 2>&1 || bad "$c: dry run: exit $?"
    # (rollback.sh does not know the instance: every one of the template.)
    x2="$U@2.service"
    [ $how = b ] || x2="$U@*.service"
    for x in $U-one.service "$x2"; do grep 'units: stop ' "$S/dry.out" | grep -qF -- "$x" || bad "$c: the dry run does not stop $x"; done
    roll $c $how
    down $c
    echo "$c: done"

    c="7$how"
    d_gone
    printf '[Socket]\nListenStream=127.0.0.1:%s\n[Install]\nWantedBy=sockets.target\n' $PORT > "$S/new/$U.socket"
    printf '[Unit]\nStartLimitIntervalSec=0\n[Service]\nExecStartPre=/bin/sh -c "echo x >> %s/starts"\nExecStart=%s/prog sock\n' "$S" "$E" > "$S/new/$U.service"
    start $U.socket $U.service -- "systemctl start $U.socket"
    python3 - $PORT <<'PY2' &
import socket, sys, time
while True:
    try: socket.create_connection(("127.0.0.1", int(sys.argv[1])), 0.2).close()
    except OSError: pass
    time.sleep(0.002)
PY2
    CONN=$!
    for _ in $(seq 50); do systemctl is-active --quiet $U.service && break; sleep 0.1; done
    is $c $U.service active
    roll $c $how
    down $c
    [ "$(wc -l < "$S/starts")" = 1 ] || bad "$c: the service was started $(wc -l < "$S/starts") times"
    ! ss -Hltn "sport = :$PORT" | grep . || bad "$c: the socket still listens"
    echo "$c: done"

    c="8$how"
    d_gone
    printf '[Service]\nExecStart=/bin/sleep infinity\n' > "$S/new/$U-one.service"
    start $U-one.service -- "systemctl start $U-one"
    echo '# by hand' >> $UD/$U-one.service
    systemctl daemon-reload
    rc=0
    if [ $how = b ]; then rb "$TX" --skip-conflicts; else sh "$T/rollback.sh" --skip-conflicts; fi > "$S/rb.out" 2>&1 || rc=$?
    [ $rc = 4 ] || { cat "$S/rb.out"; die "$c: --skip-conflicts: exit $rc"; }
    systemctl start $U-one.service
    roll $c $how --force
    down $c
    echo "$c: done"

    for v in OnSuccess Upholds; do
        c="9$how, $v"
        d_gone
        printf '[Unit]\n%s=%s-a.service\n[Service]\nExecStart=/bin/sleep infinity\n' $v $U > "$S/new/$U-b.service"
        printf '[Service]\nExecStart=%s/prog a\n' "$E" > "$S/new/$U-a.service"
        start $U-a.service $U-b.service -- "systemctl start $U-a $U-b"
        roll "$c" $how
        sleep 0.2
        down "$c"
        echo "$c: done"
    done
done
no_bad
