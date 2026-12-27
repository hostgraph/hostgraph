# Which file a unit runs from once the rollback is done (docs/rollback.md ->
# Units, "Three questions"): only a unit left without any is stopped for
# good; one with a file from before runs on, from that file. By the binary
# (b) and by rollback.sh (s). Every unit says in V whether it runs with the
# settings from before ("old") or the session's ("new").
# 1. A full unit file in /etc over the one from before (`systemctl edit
#    --full`): a service; a socket (its old port listens, the new one does
#    not); an instance's own file over its template; a template over the
#    template. Also in another boot.
# 2. The same for a service that was down before and that the session
#    started: down after. Both files the session's: it goes.
# 3. A unit file that was somewhere else and that the session moved into
#    place, started after the session: stopped before the file moves back.
# 4. A template's drop-in, and its unit file written in place: the running
#    instance is restarted.
# 5. What is no question of the file: an alias link the session made to a
#    unit from before (that unit runs on); an instance with its own file from
#    before under a template of the session (it runs on, the other goes); a
#    mask, which is no file; an
#    instance named like a socket with Accept=no (no connection: it goes).
# 6. A unit without a file on disk before, which a generator made: from an init
#    script (systemd-sysv-generator) and by a generator of its own; both make
#    none while the session's file is there. Up before: restarted, also in
#    another boot; down before: down after.
# timeout: 900
source "$E2E/lib.sh"
setup rb-units-file
[ "$(cat /proc/1/comm)" = systemd ] || skip "PID 1 is not systemd"
U=hgt-uf
UD=/etc/systemd/system
LD=/usr/lib/systemd/system
P0=2261
P1=2262
had_gen=$([ -d /etc/systemd/system-generators ] && echo y || echo n)
f_gone() {
    systemctl stop "$U*.socket" > /dev/null 2>&1 || true
    systemctl kill -s KILL "$U*" > /dev/null 2>&1 || true
    systemctl stop "$U*" > /dev/null 2>&1 || true
    rm -f /etc/init.d/$U /etc/systemd/system-generators/$U /run/$U.pid
    [ $had_gen = y ] || rmdir /etc/systemd/system-generators 2> /dev/null || true
    for d in $UD $LD; do rm -rf "${d:?}/${U:?}".* "${d:?}/${U:?}"@* "${d:?}/${U:?}"-*; done
    systemctl daemon-reload || true
    systemctl reset-failed "$U*" > /dev/null 2>&1 || true
    return 0
}
CLEANUP_HOOK=f_gone
mkdir -p "$S/new"
svc() { printf '[Unit]\nDescription=Hostgraph e2e %s\nStartLimitIntervalSec=0\n[Service]\nEnvironment=V=%s\nExecStart=/bin/sleep infinity\n' "$1" "$1"; }
# A service that answers "VERSION" on the socket systemd gives it.
cat > "$S/answer" <<'PY'
#!/usr/bin/python3
import os, socket
s = socket.socket(fileno=3)
while True:
    c, _ = s.accept(); c.sendall(os.environ["V"].encode() + b"\n"); c.close()
PY
chmod +x "$S/answer"
sock() { printf '[Unit]\nDescription=Hostgraph e2e socket\nBefore=%s.service\n[Socket]\nListenStream=127.0.0.1:%s\n' $U "$1"; }
listens() { ss -Hltn "sport = :$1" | qgrep .; }
ask() { python3 -c 'import socket,sys; print(socket.create_connection(("127.0.0.1", int(sys.argv[1])), 5).makefile().readline().strip())' "$1" 2>&1 | tail -n 1; }
pid() { # (an init script's unit has no main process)
    local p
    p=$(systemctl show -p MainPID --value "$1")
    [ "$p" != 0 ] || p=$(head -n 1 "/sys/fs/cgroup/system.slice/$1/cgroup.procs" 2> /dev/null)
    echo "${p:-0}"
}
v() { # (a simple service is "started" before its program runs: asked again)
    local x i
    for i in 1 2 3 4 5 6 7 8 9 10; do
        x=$(tr '\0' '\n' < "/proc/$(pid "$1")/environ" 2> /dev/null | sed -n 's/^V=//p')
        [ -z "$x" ] || break
        sleep 0.1
    done
    echo "$x"
}
session() { # SCRIPT
    hg -- bash -c "set -e; $1" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "$c: session failed"; }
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
roll() {
    if [ $how = b ]; then same_restarts "$c" rb "$TX"; else same_restarts "$c" sh "$T/rollback.sh"; fi
    [ $RC = 0 ] || bad "$c: exit $RC: $(tail -n 3 "$S/rb.out")"
    grep '^units: ' "$S/rb.out" | sed 's/^/    /'
}
runs() { # UNIT V: active, and with V's settings
    [ "$(systemctl show -p LoadState -p ActiveState --value "$1" | paste -sd ' ')" = "loaded active" ] || { bad "$c: $1 is $(systemctl show -p LoadState -p ActiveState --value "$1" | paste -sd ' '), wanted loaded active"; return 0; }
    [ "$(v "$1")" = "$2" ] || bad "$c: $1 runs with V=$(v "$1"), wanted $2"
}
gone() { # UNIT: nothing of it runs
    local x
    x=$(systemctl show -p ActiveState --value "$1")
    [ "$x" = inactive ] || bad "$c: $1 is $(systemctl show -p LoadState -p ActiveState --value "$1" | paste -sd ' '), wanted inactive"
}
files() { # the unit files left are those from before
    [ "$(ls -d $UD/$U* $LD/$U* 2> /dev/null | paste -sd ' ')" = "$1" ] || bad "$c: unit files: $(ls -d $UD/$U* $LD/$U* 2> /dev/null | paste -sd ' '), wanted $1"
}
svc new > "$S/new/s"
# What makes the unit when there is no file for it: V=old.
initscript() {
    cat > /etc/init.d/$U <<'EOF'
#!/bin/sh
### BEGIN INIT INFO
# Provides:          hgt-uf
# Required-Start:
# Required-Stop:
# Default-Start:     2 3 4 5
# Default-Stop:      0 1 6
# Short-Description: Hostgraph e2e init script
### END INIT INFO
case $1 in
start) V=old setsid sleep infinity > /dev/null 2>&1 < /dev/null & echo $! > /run/hgt-uf.pid ;;
stop) kill "$(cat /run/hgt-uf.pid)"; rm -f /run/hgt-uf.pid ;;
esac
EOF
    chmod +x /etc/init.d/$U
}
generator() {
    mkdir -p /etc/systemd/system-generators
    svc old > "$S/new/g"
    printf '#!/bin/sh\n[ -e %s ] || cp %s "$1/"\n' $UD/$U.service "$S/new/$U.service" > /etc/systemd/system-generators/$U
    mv "$S/new/g" "$S/new/$U.service"
    chmod +x /etc/systemd/system-generators/$U
}

for how in b s; do
    for boot in same another; do
        c="1$how, service, $boot boot"
        f_gone
        svc old > $LD/$U.service
        systemctl daemon-reload
        systemctl start $U.service
        session "cp $S/new/s $UD/$U.service; systemctl daemon-reload; systemctl restart $U.service"
        runs $U.service new
        [ $boot = same ] || another_boot
        roll
        runs $U.service old
        files $LD/$U.service
        echo "$c: done"

        c="1$how, socket, $boot boot"
        f_gone
        sock $P0 > $LD/$U.socket
        svc old | sed "s|^ExecStart=.*|ExecStart=$S/answer|; s|^\[Service\]|Requires=$U.socket\n&|" > $LD/$U.service
        systemctl daemon-reload
        systemctl start $U.socket
        [ "$(ask $P0)" = old ] || die "$c: the service does not answer"
        sock $P1 > "$S/new/k"
        session "cp $S/new/k $UD/$U.socket; systemctl daemon-reload; systemctl restart $U.socket"
        listens $P1 && ! listens $P0 || die "$c: the session's socket"
        [ $boot = same ] || another_boot
        roll
        listens $P0 || bad "$c: nothing listens on the port from before"
        ! listens $P1 || bad "$c: the session's port listens"
        [ "$(ask $P0)" = old ] || bad "$c: the service does not answer: $(ask $P0)"
        files "$LD/$U.service $LD/$U.socket"
        echo "$c: done"
    done

    c="1$how, instance"
    f_gone
    svc old > $LD/$U@.service
    systemctl daemon-reload
    systemctl start $U@1.service $U@2.service
    p2=$(pid $U@2.service)
    session "cp $S/new/s $UD/$U@1.service; systemctl daemon-reload; systemctl restart $U@1.service"
    roll
    runs $U@1.service old
    runs $U@2.service old
    [ "$(pid $U@2.service)" = "$p2" ] || bad "$c: the other instance was restarted"
    files $LD/$U@.service
    echo "$c: done"

    c="1$how, template"
    f_gone
    svc old > $LD/$U@.service
    systemctl daemon-reload
    systemctl start $U@1.service $U@2.service
    session "cp $S/new/s $UD/$U@.service; systemctl daemon-reload; systemctl restart $U@1.service; systemctl start $U@3.service"
    roll
    runs $U@1.service old
    runs $U@2.service old
    gone $U@3.service
    files $LD/$U@.service
    echo "$c: done"

    c="2$how, down before"
    f_gone
    svc old > $LD/$U.service
    systemctl daemon-reload
    session "cp $S/new/s $UD/$U.service; systemctl daemon-reload; systemctl start $U.service"
    roll
    gone $U.service
    files $LD/$U.service
    echo "$c: done"

    c="2$how, both files new"
    f_gone
    session "cp $S/new/s $LD/$U.service; cp $S/new/s $UD/$U.service; systemctl daemon-reload; systemctl start $U.service"
    roll
    gone $U.service
    grep -q "^units: stopped $U.service (its unit file goes)" "$S/rb.out" || bad "$c: not stopped before its files"
    files ""
    echo "$c: done"

    c="3$how"
    f_gone
    svc old > "$S/$U.service"
    session "mv $S/$U.service $UD/; systemctl daemon-reload"
    systemctl start $U.service
    roll
    gone $U.service
    grep -q "^units: stopped $U.service (its unit file goes)" "$S/rb.out" || bad "$c: not stopped before its file moved"
    [ -f "$S/$U.service" ] || bad "$c: the file is not back"
    files ""
    echo "$c: done"

    for k in drop-in file; do
        c="4$how, $k"
        f_gone
        svc old > $UD/$U@.service
        systemctl daemon-reload
        systemctl start $U@1.service
        if [ $k = file ]; then w="cp $S/new/s $UD/$U@.service"; else w="mkdir $UD/$U@.service.d; printf '[Service]\nEnvironment=V=new\n' > $UD/$U@.service.d/o.conf"; fi
        session "$w; systemctl daemon-reload; systemctl restart $U@1.service"
        runs $U@1.service new
        roll
        runs $U@1.service old
        files $UD/$U@.service
        echo "$c: done"
    done

    c="5$how, alias"
    f_gone
    svc old > $LD/$U.service
    systemctl daemon-reload
    systemctl start $U.service
    session "ln -s $LD/$U.service $UD/$U-alias.service; systemctl daemon-reload"
    p2=$(pid $U.service)
    roll
    runs $U.service old
    files $LD/$U.service
    echo "$c: done"

    c="5$how, own file from before"
    f_gone
    svc old > $LD/$U@2.service
    systemctl daemon-reload
    systemctl start $U@2.service
    session "cp $S/new/s $UD/$U@.service; systemctl daemon-reload; systemctl start $U@1.service"
    roll
    gone $U@1.service
    runs $U@2.service old
    files $LD/$U@2.service
    echo "$c: done"

    c="5$how, mask"
    f_gone
    svc old > $LD/$U.service
    ln -s /dev/null $UD/$U@.service
    ln -s /dev/null $UD/$U.service
    systemctl daemon-reload
    session "rm $UD/$U.service $UD/$U@.service; cp $S/new/s $UD/$U.service; cp $S/new/s $UD/$U@.service; systemctl daemon-reload"
    systemctl start $U@1.service
    roll
    # (U has the file beneath its mask; the template has only its mask.)
    [ "$(systemctl show -p ActiveState --value $U@1.service)" = inactive ] || bad "$c: $U@1 runs without a file"
    files "$UD/$U.service $UD/$U@.service $LD/$U.service"
    echo "$c: done"

    c="5$how, Accept=no"
    f_gone
    sock $P0 > $LD/$U.socket
    svc old > $LD/$U.service
    systemctl daemon-reload
    systemctl start $U.socket
    session "cp $S/new/s $UD/$U@.service; systemctl daemon-reload; systemctl start $U@1.service"
    systemctl start $U@2.service
    roll
    gone $U@1.service
    gone $U@2.service
    files "$LD/$U.service $LD/$U.socket"
    echo "$c: done"

    for k in initscript generator; do
        for boot in same another; do
            c="6$how, $k, $boot boot"
            f_gone
            $k
            systemctl daemon-reload
            systemctl start $U.service
            [ "$(v $U.service)" = old ] || die "$c: the unit from before does not run"
            session "cp $S/new/s $UD/$U.service; systemctl daemon-reload; systemctl restart $U.service"
            runs $U.service new
            [ $boot = same ] || another_boot
            roll
            runs $U.service old
            files ""
            echo "$c: done"
        done
    done
    c="6$how, initscript, down before"
    f_gone
    initscript
    systemctl daemon-reload
    [ "$(systemctl show -p LoadState -p ActiveState --value $U.service | paste -sd ' ')" = "loaded inactive" ] || die "$c: before"
    session "cp $S/new/s $UD/$U.service; systemctl daemon-reload; systemctl start $U.service"
    runs $U.service new
    roll
    gone $U.service
    files ""
    echo "$c: done"
done
no_bad
