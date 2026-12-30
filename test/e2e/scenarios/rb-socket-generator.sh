# A socket whose addresses come from a file in /etc through a systemd generator, as
# Ubuntu's ssh.socket takes its port from sshd_config: no unit file and no drop-in of it
# goes back with that file, yet after the rollback it listens where it did before the
# session. By hand, unattended (the file an access file, the units the ssh units) and with
# rollback.sh; its service idle or running. The test socket has two addresses, and only the
# first changes. Another socket, whose addresses stay, is not touched. Never the host's.
# timeout: 200
source "$E2E/lib.sh"
setup rb-socket-generator
[ -d /run/systemd/system ] || skip "PID 1 is not systemd"
# (/run is noexec on Ubuntu.)
G=/usr/local/lib/systemd/system-generators U=/run/systemd/system CFG=$E/sshd_config N=hgt-gen
made=$(d=$G; while [ ! -d "$d" ]; do echo "$d"; d=${d%/*}; done)
CLEANUP_HOOK='systemctl stop $N.socket $N.service $N-other.socket 2> /dev/null; rm -f $G/$N $U/$N.socket $U/$N.service $U/$N-other.socket $U/$N-other.service; for d in $made; do rmdir $d; done; systemctl daemon-reload; systemctl reset-failed "$N*" 2> /dev/null; true'
mkdir -p "$G"
printf '[Unit]\nStartLimitIntervalSec=0\n[Socket]\nListenStream=127.0.0.1:9322\nListenStream=127.0.0.1:9330\n' > $U/$N.socket
printf '[Socket]\nListenStream=127.0.0.1:9331\n' > $U/$N-other.socket
printf '[Unit]\nStartLimitIntervalSec=0\nRequires=%s.socket\n[Service]\nExecStart=/bin/sleep 900\nExecReload=/bin/true\n' $N > $U/$N.service
printf '[Service]\nExecStart=/bin/sleep 900\n' > $U/$N-other.service
cat > "$G/$N" <<EOF
#!/bin/sh
p=\$(sed -n 's/^Port //p' $CFG 2> /dev/null)
mkdir -p "\$1/$N.socket.d"
printf '[Socket]\nListenStream=\nListenStream=127.0.0.1:%s\nListenStream=127.0.0.1:9330\n' "\${p:-9322}" > "\$1/$N.socket.d/addresses.conf"
EOF
chmod 755 "$G/$N"
ports() { ss -Hltn 'sport >= :9322 and sport <= :9331' | awk '{print $4}' | sort | tr '\n' ' '; }
other() { systemctl show -p InvocationID --value $N-other.socket; }
WANT="127.0.0.1:9322 127.0.0.1:9330 127.0.0.1:9331 "
for how in hand unattended script; do for service in idle running; do
    systemctl stop $N.socket $N.service $N-other.socket 2> /dev/null || true
    echo "Port 9322" > "$CFG"
    systemctl daemon-reload; systemctl start $N.socket $N-other.socket
    [ $service = idle ] || systemctl start $N.service
    [ "$(ports)" = "$WANT" ] || die "$how, $service: before: $(ports)"
    hg -- sh -c "echo 'Port 9323' > $CFG; systemctl daemon-reload; systemctl restart $N.socket" > "$S/o" 2>&1 || { cat "$S/o"; die "session"; }
    [ "$(ports)" = "127.0.0.1:9323 127.0.0.1:9330 127.0.0.1:9331 " ] || die "$how, $service: the session left $(ports)"
    TX=$(hg_newtx); o=$(other); rc=0
    case $how in
    hand) rb "$TX" ;;
    unattended) rb "$TX" --unattended expired --test-ssh-units $N.socket,$N.service --test-sshd-config "$CFG" ;;
    script) sh "$STATE/tx/$TX/rollback.sh" ;;
    esac > "$S/out" 2>&1 || rc=$?
    [ $rc = 0 ] || { cat "$S/out"; die "$how, $service: exit $rc"; }
    [ "$(cat "$CFG")" = "Port 9322" ] || die "$how, $service: the file is not back"
    [ "$(ports)" = "$WANT" ] || { cat "$S/out"; die "$how, $service: listens on $(ports)"; }
    grep -q "^units: restarted $N.socket (it listens elsewhere since the files are back)$" "$S/out" || { cat "$S/out"; die "$how, $service: the restart is not reported"; }
    [ "$(other)" = "$o" ] || die "$how, $service: the other socket was restarted"
    [ "$(systemctl is-active $N.service)" = "$([ $service = idle ] && echo inactive || echo active)" ] || die "$how, $service: the service is $(systemctl is-active $N.service)"
    echo "$how, $service: listens where it did"
done; done

# rollback.sh cut off after its file step, before the units: the next run finds the file
# back and restarts the socket. A systemctl that fails is said, exit 4.
mkdir "$S/bin"
printf '#!/bin/sh\ncase "$*" in "show -p Id -p ActiveState -p Listen"*) [ -e %s/shown ] || { : > %s/shown; exit 1; } ;; esac\nexec /usr/bin/systemctl "$@"\n' "$S" "$S" > "$S/bin/systemctl"
chmod 755 "$S/bin/systemctl"
for how in fails cut; do
    hg -- sh -c "echo 'Port 9323' > $CFG; systemctl daemon-reload; systemctl restart $N.socket" > "$S/o" 2>&1 || { cat "$S/o"; die "$how: session"; }
    TX=$(hg_newtx); rc=0
    if [ $how = cut ]; then
        echo "Port 9322" > "$CFG"
        sh "$STATE/tx/$TX/rollback.sh" > "$S/out" 2>&1 || rc=$?
        [ $rc = 0 ] && [ "$(ports)" = "$WANT" ] || { cat "$S/out"; die "cut: exit $rc, listens on $(ports)"; }
    else
        PATH=$S/bin:$PATH sh "$STATE/tx/$TX/rollback.sh" > "$S/out" 2>&1 || rc=$?
        [ $rc = 4 ] && grep -q "systemctl show failed" "$S/out" || { cat "$S/out"; die "fails: exit $rc"; }
        systemctl restart $N.socket
    fi
    echo "rollback.sh, $how: as it should"
done

# A second run has nothing to do; --no-units restarts nothing.
rc=0; rb "$TX" > "$S/out" 2>&1 || rc=$?
! grep -q "restarted $N" "$S/out" || { cat "$S/out"; die "again: restarted"; }
hg -- sh -c "echo 'Port 9323' > $CFG; systemctl daemon-reload; systemctl restart $N.socket" > "$S/o" 2>&1
rb "$(hg_newtx)" --no-units > "$S/out" 2>&1 || true
[ "$(cat "$CFG")" = "Port 9322" ] && ports | grep -q :9323 || { cat "$S/out"; die "--no-units: listens on $(ports)"; }
echo "--no-units: the socket is left"
