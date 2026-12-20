# sshd's environment file (/etc/default/ssh: SSHD_OPTS, read when sshd
# starts) put back in the same boot: the service is restarted, not
# reloaded (a reload keeps the options it started with). A test sshd on
# 127.0.0.1 stands for the host's, as Debian's ssh.service runs it (no
# socket activation: under Ubuntu's ssh.socket the port is the socket's,
# from sshd_config): EnvironmentFile=-$E/default-ssh, ExecStart=sshd -D
# $SSHD_OPTS. The host's sshd is never the subject.
#
# 1. The session moves it to another port (SSHD_OPTS -p) and restarts it;
#    the rollback restarts it (EnvironmentFiles), it listens on the old
#    port again, not on the session's.
# 2. Unattended (D17), with the test sshd as the access rules' ssh units
#    (--test-ssh-units, --test-sshd-config): the session changes the
#    port and the sshd config (a Banner), and the config changes again
#    after the session (forced back); the rollback restarts it once (for
#    the environment file), no ssh reload after the restart, the old
#    port and no banner.
source "$E2E/lib.sh"
setup rb-ssh-default
[ -d /run/systemd/system ] || skip "PID 1 is not systemd"
[ -x /usr/sbin/sshd ] || skip "no sshd"
[ -d /run/sshd ] || skip "no /run/sshd (the host's ssh.service makes it; the test sshd needs it)"
UD=/usr/local/lib/systemd/system
SVC=hgt-sshdef.service
SOCK=hgt-sshdef.socket # never made: the test ssh units' socket name
CFG=$E/sshd_config
DEF=$E/default-ssh
P0=2241
P1=2242
made_ud= made_parent=
[ -d $UD ] || made_ud=1
[ -d ${UD%/*} ] || made_parent=1
sshdef_cleanup() {
    systemctl stop $SVC > /dev/null 2>&1 || true
    rm -f $UD/$SVC
    [ -z "$made_ud" ] || rmdir $UD 2> /dev/null || true
    [ -z "$made_parent" ] || rmdir ${UD%/*} 2> /dev/null || true
    systemctl daemon-reload || true
    systemctl reset-failed $SVC > /dev/null 2>&1 || true
    return 0
}
CLEANUP_HOOK=sshdef_cleanup

sshc() { # PORT ARGS...: a client to the test sshd
    local port=$1
    shift
    ssh -p "$port" -i "$S/key" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
        -o BatchMode=yes -o ConnectTimeout=5 -o LogLevel=ERROR root@127.0.0.1 "$@"
}
banner() { # PORT: what a new connection prints before the login
    ssh -p "$1" -i "$S/key" -o LogLevel=INFO -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
        -o BatchMode=yes -o ConnectTimeout=5 root@127.0.0.1 true 2>&1
}
listening() { ss -Hltn "sport = :$1" | grep -q .; }
mainpid() { systemctl show -p MainPID --value $SVC; }
expect() {
    grep -qxF -- "$1" "$S/rb.out" || { cat "$S/rb.out"; die "$2: no line: $1"; }
}

ssh-keygen -q -t ed25519 -N '' -f "$S/key"
ssh-keygen -q -t ed25519 -N '' -f "$E/host_ed25519"
cp "$S/key.pub" "$E/authorized_keys"
echo "hostgraph test banner" > "$E/banner"
mkdir -p $UD
# As the host's ssh.service: the options from the environment file. The
# config through a variable, so the environment file is the only path
# the unit names (the restart rule would also act on a config path in
# its Exec lines). No start limit: the scenario restarts it more than 5
# times in 10 s.
printf '[Unit]\nDescription=Hostgraph test sshd (rb-ssh-default)\nStartLimitIntervalSec=0\n[Service]\nEnvironment="HGT_SSHD_CFG=-f %s"\nEnvironmentFile=-%s\nExecStartPre=/usr/sbin/sshd -t $HGT_SSHD_CFG $SSHD_OPTS\nExecStart=/usr/sbin/sshd -D $HGT_SSHD_CFG $SSHD_OPTS\nExecReload=/usr/sbin/sshd -t $HGT_SSHD_CFG $SSHD_OPTS\nExecReload=/bin/kill -HUP $MAINPID\nKillMode=process\nType=notify\n' \
    "$CFG" "$DEF" > $UD/$SVC

prepare() { # the test sshd on $P0, from the files as before the session
    cat > "$CFG" << EOF
ListenAddress 127.0.0.1
HostKey $E/host_ed25519
AuthorizedKeysFile $E/authorized_keys
PermitRootLogin prohibit-password
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM yes
StrictModes no
PidFile none
EOF
    printf '# test sshd options (as /etc/default/ssh)\nSSHD_OPTS="-p %s"\n' $P0 > "$DEF"
    systemctl daemon-reload
    systemctl restart $SVC || { journalctl -u $SVC -n 20 --no-pager; die "cannot start $SVC"; }
    sshc $P0 true || die "the test sshd does not answer on $P0"
    ! listening $P1 || die "something listens on $P1 before the session"
}

# The session: SSHD_OPTS to the other port (and $1: a Banner in the
# config), then the restart that applies it.
session() {
    hg -- bash -c "
        sed -i 's/-p $P0/-p $P1/' '$DEF' &&
        { [ -z '$1' ] || echo 'Banner $E/banner' >> '$CFG'; } &&
        systemctl restart $SVC" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "session failed"; }
    sshc $P1 true || die "the test sshd does not answer on $P1 after the session"
    ! listening $P0 || die "the test sshd still listens on $P0 after the session"
}

after() { # CASE: the test sshd as before the session
    local pid0=$2
    [ "$(mainpid)" != "$pid0" ] || die "$1: the test sshd was not restarted (main pid $pid0)"
    sshc $P0 true || die "$1: the test sshd does not answer on $P0 after the rollback"
    ! listening $P1 || die "$1: something still listens on $P1 after the rollback"
    grep -q "^SSHD_OPTS=\"-p $P0\"$" "$DEF" || die "$1: $DEF not back"
}

# 1. Attended.
prepare
session ""
TX=$(basename "$(txdir)")
PID1=$(mainpid)
rc=0
rb "$TX" > "$S/rb.out" 2>&1 || rc=$?
[ $rc = 0 ] || { cat "$S/rb.out"; die "1: rollback exit $rc"; }
expect "units: restarted $SVC ($DEF put back (EnvironmentFiles))" 1
! grep -q "reloaded $SVC" "$S/rb.out" || { cat "$S/rb.out"; die "1: the test sshd was reloaded"; }
after 1 "$PID1"

# 2. Unattended, the test sshd as the access rules' ssh units.
prepare
session banner
case "$(banner $P1)" in *"hostgraph test banner"*) ;; *) die "2: no banner after the session" ;; esac
# A change after the session: the config is a conflict, forced back
# (D17), which is followed by the ssh reload unless sshd was restarted.
echo "# changed after the session" >> "$CFG"
TX=$(basename "$(txdir)")
PID1=$(mainpid)
rc=0
rb "$TX" --unattended expired --test-ssh-units $SOCK,$SVC --test-sshd-config "$CFG" > "$S/rb.out" 2>&1 || rc=$?
[ $rc = 0 ] || { cat "$S/rb.out"; die "2: rollback exit $rc"; }
expect "units: restarted $SVC ($DEF put back (EnvironmentFiles))" 2
[ "$(grep -c "restarted $SVC" "$S/rb.out")" = 1 ] || { cat "$S/rb.out"; die "2: not exactly one restart of $SVC"; }
! grep -q "reloaded $SVC" "$S/rb.out" || { cat "$S/rb.out"; die "2: the test sshd was reloaded after its restart"; }
after 2 "$PID1"
case "$(banner $P0)" in *"hostgraph test banner"*) die "2: the banner is still shown after the rollback" ;; esac
echo "ok: the environment file put back restarts the test sshd (attended and unattended), old port back"
