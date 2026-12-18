#!/usr/bin/env bash
# Spike 1a (phase 3, step 1): sshd and a silent peer. On a test machine, as
# root, from /root/hostgraph/test/spike (test/spike/run.sh starts it).
#
#   sshd-silent.sh CASE
#
#   survey   OpenSSH version, sshd -T, ssh.socket and its generator, the
#            kernel's TCP timers, ptrace_scope; the process chain of a login
#            and of a channel over a ControlMaster connection
#   idle     drop the client silently at an idle prompt: time until sshd
#            closes the connection (cap CAP s, default 9000)
#   output   the same with output pending (a loop printing every second)
#   ka       option (e): keepalive 30/10/127 set through pidfd_getfd on the
#            login socket; time to 3 unanswered probes (idle prompt and a
#            silent command), the count back to 0 when the peer answers, the
#            old values put back; and when the kernel itself resets (idle)
#   outage   keepalive set, a command running (output, silent), the client
#            dropped for 60 s and for 300 s, then let through: what (d) and
#            (e) saw, whether the connection and the command survived
#   outage1 LABEL  one of outage's runs (output-60, silent-60, output-300, silent-300)
#   netem    (d) on a slow, lossy, healthy link (300 ms, 20% loss each way)
#   cleanup  remove every namespace, sshd and client of this spike
#
# Every case has its own network namespace hgs1a<N>, a veth to the host
# namespace (10.250.<N>.1 host side, .2 inside), a second sshd on port 2299
# inside it run with the machine's own sshd_config (and drop-ins), and an ssh
# client in the host namespace. Silence is an nft table inside the namespace
# dropping the client's packets both ways. Nothing touches the host's sshd,
# firewall or routes. Logs: /var/tmp/hg-spike/1a/<case>.log, one RESULT line
# per measurement.
set -u
H=$(cd "$(dirname "$0")" && pwd)
W=/var/tmp/hg-spike/1a
PORT=2299
CAP=${CAP:-9000}
mkdir -p "$W"
ts() { date -u +%H:%M:%S; }
log() { printf '%s %s\n' "$(ts)" "$*"; }
SSHC=(ssh -tt -i "$W/id" -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
      -o LogLevel=ERROR -o BatchMode=yes -o ControlMaster=no -o ControlPath=none)

key() {
    [ -f "$W/id" ] || ssh-keygen -q -t ed25519 -N '' -C hg-spike-1a -f "$W/id"
    cp "$W/id.pub" "$W/authorized_keys"; chmod 600 "$W/authorized_keys"
}

setup() { # N
    local n=$1 ns=hgs1a$1
    ip netns del $ns 2>/dev/null
    ip netns add $ns
    ip link add hgs1a${n}h type veth peer name hgs1a${n}n
    ip link set hgs1a${n}n netns $ns
    ip addr add 10.250.$n.1/30 dev hgs1a${n}h && ip link set hgs1a${n}h up
    tc qdisc add dev hgs1a${n}h ingress
    ip -n $ns addr add 10.250.$n.2/30 dev hgs1a${n}n
    ip -n $ns link set hgs1a${n}n up && ip -n $ns link set lo up
    mkdir -p /run/sshd
    ip netns exec $ns /usr/sbin/sshd -e -p $PORT -o ListenAddress=10.250.$n.2 \
        -o AuthorizedKeysFile="$W/authorized_keys" -o StrictModes=no \
        -o PidFile="$W/sshd$n.pid" -o PermitRootLogin=prohibit-password 2>>"$W/sshd$n.log"
    sleep 1
}

connpid() { # N -> the connection's process that lives as long as it (holds the socket)
    # During authentication a short-lived process holds it too: prefer the
    # privileged per-connection process ("[priv]"), which stays.
    local p q
    p=$(ip netns exec hgs1a$1 ss -tnpH state established "( sport = :$PORT )" 2>/dev/null |
        grep -o 'pid=[0-9]*' | cut -d= -f2)
    for q in $p; do
        tr '\0' ' ' < /proc/$q/cmdline 2>/dev/null | grep -q '\[priv\]' && { echo $q; return; }
    done
    echo "$p" | head -n 1
}

connect() { # N [CMD...]: client in the background; waits for the connection
    local n=$1; shift
    rm -f "$W/in$n"; mkfifo "$W/in$n"
    sleep 1000000 > "$W/in$n" 2>/dev/null & echo $! > "$W/keeper$n"
    "${SSHC[@]}" root@10.250.$n.2 "$@" < "$W/in$n" > "$W/out$n" 2>&1 &
    echo $! > "$W/client$n"
    local i p
    for i in $(seq 50); do
        p=$(connpid $n)
        if [ -n "$p" ]; then
            sleep 2; p=$(connpid $n)   # past authentication
            echo "$p" > "$W/conn$n"; return 0
        fi
        sleep 0.2
    done
    log "no connection for case $n"; cat "$W/out$n" "$W/sshd$n.log" 2>/dev/null; return 1
}

# Silence is dropped at the receiver on both ends, as a loss on the wire:
# the client's packets in the namespace's input hook, the server's on the
# host-side veth's ingress (tc, on the spike's own link). A drop in the
# sender's output hook is not a loss: the transmit fails locally, TCP keeps
# the data unsent (unacked 0) and runs the zero-window probe timer instead
# of retransmitting (seen on 7.0; docs/notes.md -> Spike 1a).
drop() {
    ip netns exec hgs1a$1 nft -f - <<EOF
table inet hgs1adrop {
  chain i { type filter hook input priority -10; ip saddr 10.250.$1.1 drop; }
}
EOF
    tc filter add dev hgs1a${1}h ingress protocol ip prio 1 matchall action drop ||
        log "tc ingress drop failed on hgs1a${1}h"
}
undrop() {
    ip netns exec hgs1a$1 nft delete table inet hgs1adrop
    tc filter del dev hgs1a${1}h ingress prio 1
}

alive() { kill -0 "$(cat "$W/conn$1")" 2>/dev/null; }

sample() { # N T0: one line, (d) from ss (sock_diag, read only), (e) from TCP_INFO
    local n=$1 t0=$2 s ti
    s=$(ip netns exec hgs1a$n ss -tinH state established "( sport = :$PORT )" 2>/dev/null | tr -s ' \n\t' '   ' |
        grep -oE '(unacked|lastsnd|lastack|retrans|backoff):[^ ]*' | tr '\n' ' ')
    if alive $n; then ti=$(python3 -I "$H/tcpka.py" info "$(cat "$W/conn$n")" $PORT 2>/dev/null); else ti=closed; fi
    echo "t=$(( $(date +%s) - t0 )) ss[ $s] ti=$ti"
}
probes() { python3 -I "$H/tcpka.py" info "$(cat "$W/conn$1")" $PORT 2>/dev/null | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["probes"])' 2>/dev/null; }
rcmd() { # N: a remote command's pid, written by the command itself
    cat "$W/rpid$1" 2>/dev/null
}
oldka() { # N -> "ON IDLE INTVL CNT" as `set` found them
    python3 -I -c 'import json,sys; o=json.load(open(sys.argv[1]))["old"]; print(o["keepalive"], o["idle"], o["intvl"], o["cnt"])' "$W/kaold$1"
}
ralive() { local p; p=$(rcmd $1); [ -n "$p" ] && kill -0 "$p" 2>/dev/null; }
OUTCMD() { echo "echo \$\$ > $W/rpid$1; exec sh -c 'while sleep 1; do date; done'"; }
SILCMD() { echo "echo \$\$ > $W/rpid$1; exec sleep 1000000"; }

# Wait until the connection closes (or CAP), sampling every 5 s for 10 min,
# then every 60 s. Prints the seconds or "cap".
until_closed() { # N T0 LOGFILE
    local n=$1 t0=$2 f=$3 e
    while :; do
        e=$(( $(date +%s) - t0 ))
        alive $n || { echo $e; return; }
        [ $e -ge $CAP ] && { echo cap; return; }
        if [ $e -lt 600 ] || [ $(( e % 60 )) -lt 5 ]; then sample $n $t0 >> "$f"; fi
        sleep 5
    done
}

case_survey() {
    log "uname: $(uname -r)"; log "$(sshd -V 2>&1 | head -n 1)"
    log "sshd -T:"; sshd -T 2>/dev/null | grep -E '^(port|listenaddress|clientalive[a-z]*|tcpkeepalive|authorizedkeysfile|usedns|maxsessions) '
    log "ssh units: ssh.socket $(systemctl is-enabled ssh.socket 2>&1)/$(systemctl is-active ssh.socket 2>&1), ssh.service $(systemctl is-enabled ssh.service 2>&1)/$(systemctl is-active ssh.service 2>&1)"
    log "ssh.socket:"; systemctl cat ssh.socket 2>/dev/null | grep -vE '^\s*(#|$)'
    log "generators:"; ls /usr/lib/systemd/system-generators /lib/systemd/system-generators 2>/dev/null | grep -i ssh
    local d; for d in /run/systemd/generator /run/systemd/generator.early /run/systemd/generator.late; do
        [ -d $d/ssh.socket.d ] && { log "$d/ssh.socket.d:"; cat $d/ssh.socket.d/* 2>/dev/null; }
    done
    log "kernel: $(sysctl -n net.ipv4.tcp_keepalive_time net.ipv4.tcp_keepalive_intvl net.ipv4.tcp_keepalive_probes net.ipv4.tcp_retries2 | tr '\n' ' ')(keepalive_time intvl probes retries2), ptrace_scope $(sysctl -n kernel.yama.ptrace_scope 2>/dev/null || echo none)"
    log "LSMs: $(cat /sys/kernel/security/lsm 2>/dev/null)"
    # ptrace_scope 3 cannot be lowered without a reboot: the refusal is shown
    # through the same check (ptrace_may_access, EPERM) as an unprivileged
    # user against a root process.
    local lp; lp=$(pgrep -o -x sshd || pgrep -o sshd)
    install -m 0755 "$H/tcpka.py" /var/tmp/hg-spike/tcpka-nobody.py
    log "pidfd_getfd as nobody on sshd ($lp): $(cd / && setpriv --reuid=65534 --regid=65534 --clear-groups python3 -I /var/tmp/hg-spike/tcpka-nobody.py getfd "$lp" 3 2>&1; echo " exit $?")"
    rm -f /var/tmp/hg-spike/tcpka-nobody.py
    log "process chain of this script (the driver's login):"
    local p=$$; while [ "$p" -gt 1 ]; do ps -o pid=,ppid=,lstart=,comm=,args= -p "$p"; p=$(ps -o ppid= -p "$p" | tr -d ' '); done
    setup 10
    local chain='p=$$; while [ "$p" -gt 1 ]; do ps -o pid=,ppid=,lstart=,comm=,args= -p "$p"; p=$(ps -o ppid= -p "$p" | tr -d " "); done'
    log "process chain of a login to the test sshd:"
    ssh -i "$W/id" -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o BatchMode=yes root@10.250.10.2 "$chain"
    log "ControlMaster: master opened, then 3 s later a channel over it:"
    ssh -M -S "$W/cm.sock" -fN -i "$W/id" -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o BatchMode=yes root@10.250.10.2
    sleep 3
    ssh -S "$W/cm.sock" -o LogLevel=ERROR x "$chain"
    log "the connection's processes on the server (ss):"
    ip netns exec hgs1a10 ss -tnpH state established "( sport = :$PORT )"
    ssh -S "$W/cm.sock" -O exit x 2>/dev/null
    teardown 10
}

case_idle() {
    setup 1; connect 1 || return 1; sleep 5
    local t0=$(date +%s) r; drop 1; log "dropped (idle prompt)"
    r=$(until_closed 1 $t0 "$W/idle.samples"); log "RESULT idle: sshd closed the connection after ${r} s"
    teardown 1
}

case_output() {
    setup 2; connect 2 "$(OUTCMD 2)" || return 1; sleep 5
    local t0=$(date +%s) r; drop 2; log "dropped (output pending)"
    r=$(until_closed 2 $t0 "$W/output.samples"); log "RESULT output: sshd closed the connection after ${r} s"
    teardown 2
}

ka_case() { # N LABEL CMD...: keepalive, drop, time to 3 probes, let through, back to 0
    local n=$1 label=$2; shift 2
    setup $n; connect $n "$@" || return 1; sleep 5
    local pid; pid=$(cat "$W/conn$n")
    python3 -I "$H/tcpka.py" set "$pid" $PORT 30 10 127 > "$W/kaold$n"
    log "$label: set: $(cat "$W/kaold$n")"
    sleep 35   # past KEEPIDLE on a healthy link: probes answered
    log "$label: healthy after 35 s: $(sample $n $(date +%s))"
    local t0=$(date +%s) e p
    drop $n; log "$label: dropped"
    while :; do
        e=$(( $(date +%s) - t0 )); p=$(probes $n)
        [ "${p:-0}" -ge 3 ] && { log "RESULT ka $label: 3 unanswered probes after $e s"; break; }
        [ $e -ge 300 ] && { log "RESULT ka $label: fewer than 3 probes after 300 s ($p)"; break; }
        sleep 1
    done
    sample $n $t0 >> "$W/ka.samples"
    undrop $n; t0=$(date +%s)
    while :; do
        e=$(( $(date +%s) - t0 )); p=$(probes $n)
        [ "${p:-9}" = 0 ] && { log "RESULT ka $label: probe count back to 0 $e s after the peer answers again"; break; }
        [ $e -ge 120 ] && { log "RESULT ka $label: count still $p 120 s after the peer answers"; break; }
        sleep 1
    done
    log "$label: alive $(alive $n && echo yes || echo no), remote command alive $(ralive $n && echo yes || echo n/a)"
    [ "$label" = idle-prompt ] && stretch $n
    log "$label: restore: $(python3 -I "$H/tcpka.py" restore "$pid" $PORT $(oldka $n))"
    log "$label: read back: $(python3 -I "$H/tcpka.py" get "$pid" $PORT)"
    teardown $n
}

stretch() { # N: after a loss, stretch the interval; do probes still come at 10 s?
    local n=$1 t0 p0 p
    drop $n; sleep 1
    while [ "$(probes $n)" -lt 2 ] 2>/dev/null; do sleep 1; done
    p0=$(probes $n)
    log "stretch: at $p0 probes, set: $(python3 -I "$H/tcpka.py" set "$(cat "$W/conn$n")" $PORT 30 600 127)"
    t0=$(date +%s)
    while [ $(( $(date +%s) - t0 )) -lt 90 ]; do sleep 5; done
    p=$(probes $n)
    log "RESULT ka stretch: probes $p0 -> $p in 90 s after KEEPINTVL 10 -> 600 (a reset bound of about 127 x 600 s if it holds)"
    undrop $n; sleep 15
    python3 -I "$H/tcpka.py" set "$(cat "$W/conn$n")" $PORT 30 10 127 >/dev/null
}

case_ka() {
    ka_case 3 idle-prompt
    ka_case 4 silent-command "$(SILCMD 4)"
    # How long the kernel keeps a silent peer with keepalive 30/10/127 (idle).
    setup 5; connect 5 || return 1; sleep 5
    log "reset: set: $(python3 -I "$H/tcpka.py" set "$(cat "$W/conn5")" $PORT 30 10 127)"
    local t0=$(date +%s) r; drop 5
    r=$(until_closed 5 $t0 "$W/ka-reset.samples"); log "RESULT ka reset: the connection closed after ${r} s (keepalive 30/10/127, idle)"
    teardown 5
}

outage_case() { # N LABEL SECONDS CMD
    local n=$1 label=$2 secs=$3; shift 3
    setup $n; connect $n "$@" || return 1; sleep 5
    python3 -I "$H/tcpka.py" set "$(cat "$W/conn$n")" $PORT 30 10 127 > "$W/kaold$n"
    log "$label: set: $(cat "$W/kaold$n")"
    sleep 35
    local t0=$(date +%s) e maxp=0 maxack=0 p a
    drop $n; log "$label: dropped for $secs s"
    while [ $(( $(date +%s) - t0 )) -lt $secs ]; do
        sample $n $t0 >> "$W/outage-$label.samples"
        sleep 5
    done
    undrop $n; log "$label: let through"
    sleep 60; sample $n $t0 >> "$W/outage-$label.samples"
    maxp=$(grep -o '"probes": [0-9]*' "$W/outage-$label.samples" | awk '{ if ($2>m) m=$2 } END { print m+0 }')
    maxack=$(grep -oE 'lastack:[0-9]+' "$W/outage-$label.samples" | cut -d: -f2 | sort -n | tail -n 1)
    log "RESULT outage $label: connection $(alive $n && echo survived || echo CLOSED), command $(ralive $n && echo survived || echo GONE), max probes $maxp, max lastack ${maxack:-0} ms, after: $(sample $n $t0)"
    python3 -I "$H/tcpka.py" restore "$(cat "$W/conn$n")" $PORT $(oldka $n) >/dev/null 2>&1
    teardown $n
}

case_outage() {
    outage_case 6 output-60 60 "$(OUTCMD 6)" &
    outage_case 7 silent-60 60 "$(SILCMD 7)" &
    outage_case 8 output-300 300 "$(OUTCMD 8)" &
    outage_case 9 silent-300 300 "$(SILCMD 9)" &
    wait
}

case_dropcheck() { # the drop is a loss on the wire: output pending gives unacked > 0 and retransmits
    setup 12; connect 12 "$(OUTCMD 12)" || return 1; sleep 5
    local t0=$(date +%s) i; drop 12
    for i in 1 2 3 4; do sleep 5; sample 12 $t0; done
    undrop 12; sleep 5; sample 12 $t0
    log "dropcheck: connection $(alive 12 && echo alive || echo closed)"
    teardown 12
}

case_outage1() { # LABEL: one of case_outage's runs again
    case $1 in
        output-60) outage_case 6 output-60 60 "$(OUTCMD 6)" ;;
        silent-60) outage_case 7 silent-60 60 "$(SILCMD 7)" ;;
        output-300) outage_case 8 output-300 300 "$(OUTCMD 8)" ;;
        silent-300) outage_case 9 silent-300 300 "$(SILCMD 9)" ;;
        *) echo "outage1: unknown $1" ;;
    esac
}

case_netem() {
    setup 11; connect 11 "echo \$\$ > $W/rpid11; exec sh -c 'while :; do date; head -c 3000 /dev/urandom | base64; sleep 0.2; done'" || return 1
    sleep 5
    tc qdisc add dev hgs1a11h root netem delay 300ms loss 20%
    ip netns exec hgs1a11 tc qdisc add dev hgs1a11n root netem delay 300ms loss 20%
    local t0=$(date +%s); log "netem on both ends: 300 ms, 20% loss, 180 s"
    while [ $(( $(date +%s) - t0 )) -lt 180 ]; do sample 11 $t0 >> "$W/netem.samples"; sleep 5; done
    local maxack; maxack=$(grep -oE 'lastack:[0-9]+' "$W/netem.samples" | cut -d: -f2 | sort -n | tail -n 1)
    log "RESULT netem: connection $(alive 11 && echo survived || echo CLOSED), max lastack ${maxack:-0} ms with output pending"
    teardown 11
}

teardown() { # N
    local n=$1
    [ -f "$W/client$n" ] && kill "$(cat "$W/client$n")" 2>/dev/null
    [ -f "$W/keeper$n" ] && kill "$(cat "$W/keeper$n")" 2>/dev/null
    [ -f "$W/rpid$n" ] && kill "$(cat "$W/rpid$n")" 2>/dev/null
    [ -f "$W/sshd$n.pid" ] && kill "$(cat "$W/sshd$n.pid")" 2>/dev/null
    sleep 0.5
    ip netns pids hgs1a$n 2>/dev/null | xargs -r kill 2>/dev/null
    ip netns del hgs1a$n 2>/dev/null
    ip link del hgs1a${n}h 2>/dev/null
    rm -f "$W/in$n" "$W/keeper$n" "$W/client$n" "$W/conn$n" "$W/rpid$n" "$W/sshd$n.pid"
    true
}

case_cleanup() {
    local ns
    for ns in $(ip netns list 2>/dev/null | awk '{print $1}' | grep '^hgs1a'); do teardown "${ns#hgs1a}"; done
    pkill -f 'hg-spike/1a/id' 2>/dev/null
    true
}

[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 1; }
c=${1:?usage: sshd-silent.sh survey|idle|output|ka|outage|outage1 LABEL|netem|cleanup}
key
case $c in
    survey|idle|output|ka|outage|netem|cleanup|dropcheck) "case_$c" 2>&1 | tee -a "$W/$c.log" ;;
    outage1) case_outage1 "$2" 2>&1 | tee -a "$W/outage-$2.log" ;;
    *) echo "unknown case $c" >&2; exit 2 ;;
esac
