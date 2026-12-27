# A per-connection instance (a socket with Accept=yes) is never restarted
# because a file it read was put back: the restart would cut its
# connection; the next connection reads the restored file. A test socket
# pair on 127.0.0.1 (hgt-acc.socket, Accept=yes; hgt-acc@.service, a
# test sshd in inetd mode, `sshd -i`, its options from an environment
# file); the host's ssh is never the subject.
#
# The session adds a Banner to the options in the environment file. A
# connection opened after the session (it reads the session's options)
# stays open across the rollback; after it, that connection still runs
# commands, and a new connection has no banner (the restored options).
# The binary's report names the instance: not restarted, per-connection.
# The dry run before it names it in the same words (same_restarts).
# 1. attended, binary; 2. unattended, binary; 3. rollback.sh (it
# restarts an instance only for its own files and its template's).
# systemd forgets which socket a running instance came from at every
# daemon-reload (TriggeredBy=), so the name says it (docs/rollback.md ->
# Units, "Three questions"). Each of the three ways also with
#   reload:   a daemon-reload in the session after the connection opened;
#   drop-in:  a drop-in of the session for the template: the rollback's own
#             daemon-reload, and the template's files are the instance's;
#   new-sock: the socket made in the session, the template from before.
# timeout: 600
source "$E2E/lib.sh"
setup rb-accept-instance
[ -d /run/systemd/system ] || skip "PID 1 is not systemd"
[ -x /usr/sbin/sshd ] || skip "no sshd"
[ -d /run/sshd ] || skip "no /run/sshd (the host's ssh.service makes it; the test sshd needs it)"
UD=/run/systemd/system
SOCK=hgt-acc.socket
TPL=hgt-acc@.service
CFG=$E/sshd_config
ENVF=$E/acc-env
PORT=2251
acc_cleanup() {
    [ -n "${HOLD_PID:-}" ] && kill "$HOLD_PID" 2> /dev/null
    systemctl stop $SOCK > /dev/null 2>&1 || true
    systemctl stop 'hgt-acc@*.service' > /dev/null 2>&1 || true
    rm -rf $UD/$SOCK $UD/$TPL $UD/$TPL.d
    systemctl daemon-reload || true
    systemctl reset-failed $SOCK 'hgt-acc@*.service' > /dev/null 2>&1 || true
    return 0
}
CLEANUP_HOOK=acc_cleanup

sshc() { # ARGS...: a client to the test sshd
    ssh -p $PORT -i "$S/key" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
        -o BatchMode=yes -o ConnectTimeout=5 -o LogLevel=ERROR root@127.0.0.1 "$@"
}
banner() { # what a new connection prints before the login
    ssh -p $PORT -i "$S/key" -o LogLevel=INFO -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
        -o BatchMode=yes -o ConnectTimeout=5 root@127.0.0.1 true 2>&1
}
instances() { systemctl list-units --no-legend --plain 'hgt-acc@*.service' | awk '{print $1}'; }

ssh-keygen -q -t ed25519 -N '' -f "$S/key"
ssh-keygen -q -t ed25519 -N '' -f "$E/host_ed25519"
cp "$S/key.pub" "$E/authorized_keys"
echo "hostgraph test banner" > "$E/banner"
cat > "$CFG" << EOF
HostKey $E/host_ed25519
AuthorizedKeysFile $E/authorized_keys
PermitRootLogin prohibit-password
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM yes
StrictModes no
PidFile none
EOF
printf '[Socket]\nListenStream=127.0.0.1:%s\nAccept=yes\n' $PORT > $UD/$SOCK
# The config through a variable: the environment file is the only path
# the unit names that the session changes.
printf '[Unit]\nDescription=Hostgraph test sshd per connection (rb-accept-instance)\n[Service]\nEnvironment="HGT_SSHD_CFG=-f %s"\nEnvironmentFile=-%s\nExecStart=-/usr/sbin/sshd -i $HGT_SSHD_CFG $SSHD_OPTS\nStandardInput=socket\nStandardError=journal\n' \
    "$CFG" "$ENVF" > $UD/$TPL
systemctl daemon-reload
systemctl start $SOCK || die "cannot start $SOCK"

expect() {
    grep -qxF -- "$1" "$S/rb.out" || bad "$2: no line: $1"
}

hold() { # a connection open across the rollback: it runs a command for each line it reads
    rm -f "$S/in" "$S/held.out"
    mkfifo "$S/in"
    sshc 'while read x; do echo "alive $x $$"; done' < "$S/in" > "$S/held.out" 2>&1 &
    HOLD_PID=$!
    exec 7> "$S/in"
    answers 1
    H1=$(awk '{print $3}' "$S/held.out")
}
answers() { # N: the held connection answers
    (echo "$1" >&7) 2> /dev/null || true # (SIGPIPE: the connection was cut)
    for _ in $(seq 50); do grep -q "^alive $1 " "$S/held.out" && return; sleep 0.1; done
    [ ! -e "$S/rb.out" ] || cat "$S/rb.out"
    cat "$S/held.out"
    [ "$1" != 1 ] || die "$c: the held connection does not answer"
    bad "$c: the connection open across the rollback was cut"
}
session() { # SCRIPT
    hg -- bash -c "$1" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "$c: session failed"; }
    TX=$(basename "$(txdir)")
}
opts="printf 'SSHD_OPTS=\"-oBanner=$E/banner\"\\n' > '$ENVF'"

for v in file reload drop-in new-sock; do for how in attended unattended sh; do
    c="$v, $how"
    rm -f "$S/rb.out"
    printf 'SSHD_OPTS=""\n' > "$ENVF"
    why="$ENVF put back (EnvironmentFiles)"
    case $v in
    file)
        sshc true || die "$c: the test sshd does not answer"
        case "$(banner)" in *"hostgraph test banner"*) die "$c: a banner before the session" ;; esac
        session "$opts"
        case "$(banner)" in *"hostgraph test banner"*) ;; *) die "$c: no banner after the session" ;; esac
        hold
        ;;
    reload)
        # Opened while the session runs, then the daemon-reload.
        rm -f "$S/go" "$S/ready"
        hg -- bash -c "$opts; touch $S/ready; until [ -e $S/go ]; do sleep 0.05; done; systemctl daemon-reload" > "$S/session.out" 2>&1 &
        SESS=$!
        for _ in $(seq 100); do [ -e "$S/ready" ] && break; sleep 0.1; done
        hold
        touch "$S/go"
        wait $SESS || { cat "$S/session.out"; die "$c: session failed"; }
        TX=$(basename "$(txdir)")
        ;;
    drop-in)
        session "mkdir -p $UD/$TPL.d; printf '[Service]\nEnvironment=HGT_X=1\n' > $UD/$TPL.d/x.conf; systemctl daemon-reload"
        hold
        why="its unit file or a drop-in changed"
        ;;
    new-sock)
        systemctl stop $SOCK
        mv $UD/$SOCK "$S/$SOCK"
        systemctl daemon-reload
        session "$opts; cp $S/$SOCK $UD/$SOCK; systemctl daemon-reload; systemctl start $SOCK"
        hold
        ;;
    esac
    # Only the held connection's instance is left.
    for _ in $(seq 100); do INST=$(instances); [ "$(echo "$INST" | wc -l)" = 1 ] && break; sleep 0.1; done
    [ -n "$INST" ] || die "$c: no instance of $TPL"
    case $how in
    attended) same_restarts "$c" rb "$TX" ;;
    unattended) same_restarts "$c" rb "$TX" --unattended expired ;;
    sh) same_restarts "$c" sh "$STATE/tx/$TX/rollback.sh" ;;
    esac
    [ $RC = 0 ] || { cat "$S/rb.out"; die "$c: rollback exit $RC"; }
    grep -qx 'SSHD_OPTS=""' "$ENVF" || die "$c: $ENVF not back"
    [ ! -e "$UD/$TPL.d" ] || die "$c: the drop-in is left"
    if [ $how != sh ]; then
        for u in $INST; do
            expect "units: $u: not restarted (per-connection, spawned by $SOCK with Accept=yes; new connections use the restored file; $why)" "$c"
        done
    fi
    ! grep -E "^units: (restarted|stopped) hgt-acc@" "$S/rb.out" || bad "$c: an instance was restarted or stopped"
    [ $v = new-sock ] || ! grep -E "^units: (restarted|stopped) $SOCK" "$S/rb.out" || bad "$c: the socket was restarted"
    # The held connection answers from the same process; a new one has the
    # restored options.
    answers 2
    [ "$(sed -n 's/^alive 2 //p' "$S/held.out")" = "$H1" ] || bad "$c: another process answers"
    if [ $v = new-sock ]; then
        [ ! -e $UD/$SOCK ] || die "$c: the socket's file is left"
        cp "$S/$SOCK" $UD/$SOCK
        systemctl daemon-reload
        systemctl start $SOCK
    fi
    case "$(banner)" in *"hostgraph test banner"*) die "$c: a new connection still has the session's banner" ;; esac
    exec 7>&-
    wait "$HOLD_PID" || true
    HOLD_PID=
    echo "$c: done"
done; done
no_bad
