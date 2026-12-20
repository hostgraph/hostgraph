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
# 3. As 2 with the config alone (the port unchanged): the ssh reload
#    (D17), the same main pid, no banner (what 2's "no reload" is
#    asserted against).
# 4. As 1 with the session's unit snapshot gone (as when it failed at
#    the session's start): the units are not rolled back, the restart
#    for the environment file still runs.
# 5. rollback.sh with the unit snapshot gone: the session moves the
#    port by a drop-in; rollback.sh removes it, daemon-reload, the
#    restart (its drop-in changed).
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
    rm -rf $UD/$SVC $UD/$SVC.d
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

# The session, then the restart that applies it. $1: port (SSHD_OPTS
# to the other port), banner (that and a Banner in the config),
# banner-only (the Banner alone), dropin (the other port by a drop-in).
session() {
    local port=$P1 cmd=
    case $1 in
    port) cmd="sed -i 's/-p $P0/-p $P1/' '$DEF'" ;;
    banner) cmd="sed -i 's/-p $P0/-p $P1/' '$DEF' && echo 'Banner $E/banner' >> '$CFG'" ;;
    banner-only) cmd="echo 'Banner $E/banner' >> '$CFG'" port=$P0 ;;
    dropin) cmd="mkdir $UD/$SVC.d && printf '[Service]\\nExecStart=\\nExecStart=/usr/sbin/sshd -D \$HGT_SSHD_CFG -p $P1\\n' > $UD/$SVC.d/port.conf && systemctl daemon-reload" ;;
    esac
    hg -- bash -c "$cmd && systemctl restart $SVC" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "session failed"; }
    sshc $port true || die "the test sshd does not answer on $port after the session"
    [ $port = $P0 ] || ! listening $P0 || die "the test sshd still listens on $P0 after the session"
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
session port
TX=$(basename "$(txdir)")
PID1=$(mainpid)
rc=0
rb "$TX" > "$S/rb.out" 2>&1 || rc=$?
[ $rc = 0 ] || { cat "$S/rb.out"; die "1: rollback exit $rc"; }
expect "units: restarted $SVC ($DEF put back (EnvironmentFiles))" 1
! grep -qE "^units: .*reload(ed)? $SVC" "$S/rb.out" || { cat "$S/rb.out"; die "1: the test sshd was reloaded"; }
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
! grep -qE "^units: .*reload(ed)? $SVC" "$S/rb.out" || { cat "$S/rb.out"; die "2: the test sshd was reloaded after its restart"; }
after 2 "$PID1"
case "$(banner $P0)" in *"hostgraph test banner"*) die "2: the banner is still shown after the rollback" ;; esac

# 3. The config alone, forced back: the ssh reload.
prepare
session banner-only
case "$(banner $P0)" in *"hostgraph test banner"*) ;; *) die "3: no banner after the session" ;; esac
echo "# changed after the session" >> "$CFG"
TX=$(basename "$(txdir)")
PID1=$(mainpid)
rc=0
rb "$TX" --unattended expired --test-ssh-units $SOCK,$SVC --test-sshd-config "$CFG" > "$S/rb.out" 2>&1 || rc=$?
[ $rc = 0 ] || { cat "$S/rb.out"; die "3: rollback exit $rc"; }
expect "units: reloaded $SVC (a forced sshd or PAM file (unattended))" 3
! grep -q "restarted $SVC" "$S/rb.out" || { cat "$S/rb.out"; die "3: the test sshd was restarted"; }
[ "$(mainpid)" = "$PID1" ] || die "3: the main pid changed (not a reload)"
sshc $P0 true || die "3: the test sshd does not answer on $P0 after the rollback"
case "$(banner $P0)" in *"hostgraph test banner"*) die "3: the banner is still shown after the rollback" ;; esac

# 4. No unit snapshot in the session's transaction.
prepare
session port
TX=$(basename "$(txdir)")
rm -f "$(txdir)"/systemd-before.txt "$(txdir)"/systemd-after.txt
PID1=$(mainpid)
rc=0
rb "$TX" > "$S/rb.out" 2>&1 || rc=$?
[ $rc = 0 ] || { cat "$S/rb.out"; die "4: rollback exit $rc"; }
expect "  units: not rolled back: no unit snapshot in the transaction (taken from phase 2 step 11 on); services the restored files affect are restarted all the same" 4
expect "units: restarted $SVC ($DEF put back (EnvironmentFiles))" 4
after 4 "$PID1"

# 5. rollback.sh, no unit snapshot: the drop-in removed, the restart.
prepare
session dropin
TX=$(basename "$(txdir)")
rm -f "$(txdir)"/systemd-before.txt "$(txdir)"/systemd-after.txt
rb "$TX" --script > "$S/script.out" 2>&1 || { cat "$S/script.out"; die "5: --script failed"; }
PID1=$(mainpid)
rc=0
sh "$(txdir)/rollback.sh" > "$S/rb.out" 2>&1 || rc=$?
[ $rc = 0 ] || { cat "$S/rb.out"; die "5: rollback.sh exit $rc"; }
expect "units: daemon-reload done (unit files changed)" 5
expect "units: restarted $SVC (its unit file or a drop-in changed)" 5
[ ! -e $UD/$SVC.d ] || die "5: the drop-in directory is still there"
after 5 "$PID1"
echo "ok: the environment file put back restarts the test sshd (attended, unattended, without a unit snapshot; rollback.sh too), old port back; the config alone: the ssh reload"
