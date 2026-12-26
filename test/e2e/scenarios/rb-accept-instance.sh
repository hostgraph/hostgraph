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
# 1. attended, binary; 2. unattended, binary; 3. rollback.sh (it never
# restarts an instance: its restarts are by unit file and package).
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
    rm -f $UD/$SOCK $UD/$TPL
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
    grep -qxF -- "$1" "$S/rb.out" || { cat "$S/rb.out"; die "$2: no line: $1"; }
}

for how in attended unattended sh; do
    printf 'SSHD_OPTS=""\n' > "$ENVF"
    sshc true || die "$how: the test sshd does not answer"
    case "$(banner)" in *"hostgraph test banner"*) die "$how: a banner before the session" ;; esac
    hg -- bash -c "printf 'SSHD_OPTS=\"-oBanner=$E/banner\"\\n' > '$ENVF'" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "$how: session failed"; }
    TX=$(basename "$(txdir)")
    case "$(banner)" in *"hostgraph test banner"*) ;; *) die "$how: no banner after the session" ;; esac
    # A connection open across the rollback: it runs a command for each
    # line it reads.
    rm -f "$S/in" "$S/held.out"
    mkfifo "$S/in"
    sshc 'while read x; do echo "alive $x"; done' < "$S/in" > "$S/held.out" 2>&1 &
    HOLD_PID=$!
    exec 7> "$S/in"
    echo 1 >&7
    for _ in $(seq 50); do grep -qx 'alive 1' "$S/held.out" && break; sleep 0.1; done
    grep -qx 'alive 1' "$S/held.out" || die "$how: the held connection does not answer"
    # The banner's connection is over: only the held one's instance is left.
    for _ in $(seq 100); do INST=$(instances); [ "$(echo "$INST" | wc -l)" = 1 ] && break; sleep 0.1; done
    [ -n "$INST" ] || die "$how: no instance of $TPL"
    case $how in
    attended) same_restarts $how rb "$TX" ;;
    unattended) same_restarts $how rb "$TX" --unattended expired ;;
    sh) same_restarts $how sh "$STATE/tx/$TX/rollback.sh" ;;
    esac
    [ $RC = 0 ] || { cat "$S/rb.out"; die "$how: rollback exit $RC"; }
    grep -qx 'SSHD_OPTS=""' "$ENVF" || die "$how: $ENVF not back"
    if [ $how != sh ]; then
        for u in $INST; do
            expect "units: $u: not restarted (per-connection, spawned by $SOCK with Accept=yes; new connections use the restored file; $ENVF put back (EnvironmentFiles))" $how
        done
    fi
    ! grep -qE "^units: (restarted|stopped) hgt-acc" "$S/rb.out" || { cat "$S/rb.out"; die "$how: an instance or the socket was restarted"; }
    # The held connection survived; a new one has the restored options.
    echo 2 >&7
    for _ in $(seq 50); do grep -qx 'alive 2' "$S/held.out" && break; sleep 0.1; done
    grep -qx 'alive 2' "$S/held.out" || { cat "$S/rb.out" "$S/held.out"; die "$how: the connection open across the rollback was cut"; }
    case "$(banner)" in *"hostgraph test banner"*) die "$how: a new connection still has the session's banner" ;; esac
    exec 7>&-
    wait "$HOLD_PID" || true
    HOLD_PID=
done
no_bad
