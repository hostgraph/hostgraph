# Network namespace harness for the `try` scenarios (phase 3 step 5):
# source it after lib.sh's `setup`. Nothing on the host's own network,
# sshd or firewall changes.
#
#   tn_up N          namespace hgt<N> (N: 1..250, one per scenario), a veth
#                    to the host namespace (10.251.N.1 host side, .2
#                    inside), a test sshd inside on port 2298 (its own
#                    config, host key and client key in $S/tn), lo up
#   tn_ssh ARGS...   ssh from the host namespace to root@10.251.N.2
#                    (BatchMode, no ControlMaster unless ARGS say so);
#                    TN_USER: another account than root (try-sudo)
#   tn_bg NAME ARGS...  the same in the background: $S/tn/NAME.out, pid in
#                    $S/tn/NAME.pid; a fifo keeps its stdin open (tn_in NAME)
#   tn_bg_tty NAME CMD  tn_bg with a remote terminal (ssh -tt): a shell
#                    `try` reads the lines tn_in writes as typed lines
#   tn_in NAME TEXT  write a line to that connection's stdin
#   tn_cut NAME      drop that connection's packets toward sshd (tc netem
#                    on the host end of the veth, matched by the client's
#                    port): sshd's packets still reach the client, its
#                    ACKs and answers are lost, so sshd sees silence;
#                    other connections pass (tn_netem_ok: available)
#   tn_heal          let everything through again
#   tn_down          the namespace, its sshd and clients gone
#   $TN_TRY          `$HG_BIN try` with the test sshd standing for the
#                    host's in the ssh health check (--test-ssh-units,
#                    --test-sshd-config): the sshd is a transient unit,
#                    hgt-sshd-<N>.service, in the namespace
#
# Every login that runs `confirm`, through any of tn_ssh, tn_ssh_opts, tn_bg
# and tn_bg_tty, waits 0.2 s first (tn_later).
#
# The namespace is in /run/netns, so `try` arms its watcher with
# NetworkNamespacePath=/run/netns/hgt<N> (docs/try.md).
TN_PORT=2298

tn_up() {
    TN_N=$1
    TN_NS=hgt$1
    TN_IP=10.251.$1.2
    TN_DIR=$S/tn
    mkdir -p "$TN_DIR"
    # First: whatever fails below, the namespace and the veth go.
    CLEANUP_HOOK="${CLEANUP_HOOK:-true}; tn_down"
    command -v sshd > /dev/null || [ -x /usr/sbin/sshd ] || skip "no sshd"
    ip netns del $TN_NS 2> /dev/null || true
    ip netns add $TN_NS
    ip link add ${TN_NS}h type veth peer name ${TN_NS}n
    ip link set ${TN_NS}n netns $TN_NS
    ip addr add 10.251.$1.1/30 dev ${TN_NS}h
    ip link set ${TN_NS}h up
    ip -n $TN_NS addr add $TN_IP/30 dev ${TN_NS}n
    ip -n $TN_NS link set ${TN_NS}n up
    ip -n $TN_NS link set lo up
    ssh-keygen -q -t ed25519 -N '' -C hostgraph-test -f "$TN_DIR/id"
    ssh-keygen -q -t ed25519 -N '' -C hostgraph-test-host -f "$TN_DIR/hostkey"
    cp "$TN_DIR/id.pub" "$TN_DIR/authorized_keys"
    chmod 600 "$TN_DIR/authorized_keys"
    cat > "$TN_DIR/sshd_config" <<EOF
Port $TN_PORT
ListenAddress 0.0.0.0
HostKey $TN_DIR/hostkey
AuthorizedKeysFile $TN_DIR/authorized_keys
PermitRootLogin prohibit-password
PasswordAuthentication no
KbdInteractiveAuthentication no
# PAM: with UsePAM no, sshd refuses an account whose password is locked
# (root's on the cloud images) even for a key.
UsePAM yes
StrictModes no
PidFile $TN_DIR/sshd.pid
AcceptEnv LANG LC_*
EOF
    mkdir -p /run/sshd
    # A transient unit in the namespace (NetworkNamespacePath: no mount
    # namespace of its own, cgroup2 stays, which `ip netns exec` would
    # take away): the ssh health check sees it as the host's ssh unit.
    TN_UNIT=hgt-sshd-$1.service
    systemctl stop $TN_UNIT 2> /dev/null || true
    systemctl reset-failed $TN_UNIT 2> /dev/null || true
    systemd-run --quiet --unit=$TN_UNIT --collect -p NetworkNamespacePath=/run/netns/$TN_NS \
        /usr/sbin/sshd -D -f "$TN_DIR/sshd_config" -E "$TN_DIR/sshd.log" || die "the test sshd did not start"
    TN_TRY="$HG_BIN try --test-ssh-units ,$TN_UNIT --test-sshd-config $TN_DIR/sshd_config"
    local i=0
    until ip netns exec $TN_NS ss -Hltn "sport = :$TN_PORT" | grep -q .; do
        i=$((i + 1)); [ $i -lt 50 ] || die "the test sshd does not listen"; sleep 0.1
    done
    TN_SSH=(ssh -i "$TN_DIR/id" -p $TN_PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
        -o LogLevel=ERROR -o BatchMode=yes -o ConnectTimeout=10)
    tn_ssh true || die "no login to the test sshd"
}

# Before a login that runs `confirm`: 0.2 s, so that it is certainly
# later than whatever the scenario has just seen change. D15 refuses a
# login that started within 20 ms after the last change (10 ms ticks) as
# "too close to tell which came first" (src/try/login.zig, `order`).
# Every way in calls it: tn_ssh, tn_ssh_opts, tn_bg, tn_bg_tty. By the
# subcommand, not the word: --confirm is in every `try` line.
tn_later() {
    case "$*" in *"$HG_BIN confirm "*) sleep 0.2 ;; esac
}

tn_ssh() {
    tn_later "$@"
    "${TN_SSH[@]}" -o ControlMaster=no -o ControlPath=none "${TN_USER:-root}@$TN_IP" "$@"
}

# tn_ssh with options that go before the host (ControlMaster, -tt) and the
# remote command after it.
tn_ssh_opts() { # OPTS... -- CMD...
    local opts=()
    while [ $# -gt 0 ] && [ "$1" != -- ]; do opts+=("$1"); shift; done
    shift
    tn_later "$@"
    "${TN_SSH[@]}" "${opts[@]}" "${TN_USER:-root}@$TN_IP" "$@"
}

# Before a client that starts a `try`: the previous try of $STATE
# disarmed (else the new one is refused), and the newest session noted
# (tn_watching waits for a newer one).
tn_settle() {
    case "$*" in *"$HG_BIN try "*) ;; *) return 0 ;; esac
    local i=0
    while tn_armed_here; do
        i=$((i + 1)); [ $i -lt 300 ] || die "a try of this scenario is still armed"; sleep 0.1
    done
    TN_PREV=$(tn_newtx)
}

tn_armed_here() {
    local m
    for m in /var/lib/hostgraph/armed/*; do grep -qx "state_dir=$STATE" "$m" 2> /dev/null && return 0; done
    return 1
}

# What a scenario runs in the background dies with its shell, whatever ends
# that (a SIGKILL of timeout, a cut run): cleanup is then never called, and
# a client's keeper (`sleep 1000000`) once stayed for good.
TN_BOUND=(setpriv --pdeathsig KILL)
tn_bg() { # NAME ARGS...: a client in the background, its stdin a fifo
    local name=$1; shift
    tn_settle "$@"; tn_later "$@"
    rm -f "$TN_DIR/$name.in"; mkfifo "$TN_DIR/$name.in"
    "${TN_BOUND[@]}" sleep 1000000 <> "$TN_DIR/$name.in" &
    echo $! > "$TN_DIR/$name.keeper"
    "${TN_BOUND[@]}" "${TN_SSH[@]}" -o ControlMaster=no -o ControlPath=none "${TN_USER:-root}@$TN_IP" "$@" < "$TN_DIR/$name.in" > "$TN_DIR/$name.out" 2>&1 &
    echo $! > "$TN_DIR/$name.pid"
}

tn_bg_tty() { # NAME CMD: as tn_bg, with a remote terminal
    local name=$1; shift
    tn_settle "$@"; tn_later "$@"
    rm -f "$TN_DIR/$name.in"; mkfifo "$TN_DIR/$name.in"
    "${TN_BOUND[@]}" sleep 1000000 <> "$TN_DIR/$name.in" &
    echo $! > "$TN_DIR/$name.keeper"
    "${TN_BOUND[@]}" "${TN_SSH[@]}" -tt -o ControlMaster=no -o ControlPath=none "${TN_USER:-root}@$TN_IP" "$@" < "$TN_DIR/$name.in" > "$TN_DIR/$name.out" 2>&1 &
    echo $! > "$TN_DIR/$name.pid"
}

tn_in() { printf '%s\n' "$2" > "$TN_DIR/$1.in"; }

# The client port of connection NAME (its ssh process's socket).
tn_port() {
    local pid; pid=$(cat "$TN_DIR/$1.pid")
    ss -Htnp state established "dport = :$TN_PORT" | grep "pid=$pid," | sed -E 's/^[^ ]+ +[^ ]+ +10\.251\.[0-9]+\.1:([0-9]+) .*/\1/' | head -n 1
}
tn_netem_ok() {
    modprobe sch_netem 2> /dev/null
    tc qdisc add dev ${TN_NS}h root netem loss 0% 2> /dev/null || return 1
    tc qdisc del dev ${TN_NS}h root 2> /dev/null
    true
}
tn_cut() {
    local port; port=$(tn_port "$1")
    [ -n "$port" ] || die "tn_cut: no port for $1"
    # Every priority to band 2 (1:2), not the default priomap (ssh's
    # af21 would land in band 3, cut with it); the filter alone selects
    # band 3, the netem one.
    tc qdisc replace dev ${TN_NS}h root handle 1: prio bands 3 priomap 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1
    tc qdisc replace dev ${TN_NS}h parent 1:3 handle 30: netem loss 100%
    tc filter replace dev ${TN_NS}h parent 1: protocol ip prio 1 u32 match ip sport "$port" 0xffff flowid 1:3
}
tn_heal() { tc qdisc del dev ${TN_NS}h root 2> /dev/null || true; }
tn_kill() { # NAME: the client and its stdin's keeper
    local f
    # `|| true`: under set -e a failing last command of an && list stops
    # the scenario (a client that already exited).
    for f in "$TN_DIR/$1.pid" "$TN_DIR/$1.keeper"; do [ -f "$f" ] && kill "$(cat "$f")" 2> /dev/null || true; rm -f "$f"; done
    true
}
# CLOCK_BOOTTIME in ns (the watcher's clock); sleep until one.
tn_boot_ns() { python3 -c 'import time; print(time.clock_gettime_ns(time.CLOCK_BOOTTIME))'; }
tn_until_boot() { python3 -c 'import sys, time
d = (int(sys.argv[1]) - time.clock_gettime_ns(time.CLOCK_BOOTTIME)) / 1e9
time.sleep(max(d, 0))' "$1"; }
# The last `clock` record of TX: source signal start_boot_ns deadline_boot_ns.
tn_clock() { python3 -c 'import json, sys
c = [r for r in map(json.loads, open(sys.argv[1])) if r["type"] == "clock"][-1]
print(c["source"], c.get("signal") or "-", c["start_boot_ns"], c["deadline_boot_ns"])' "$STATE/tx/$1/try.jsonl"; }
# The session's root pid: meta.json has it once the command was started
# (`arming`, then the snapshots, come first; tn_watching can be true
# before it): waited for, up to 20 s.
tn_root() {
    local i
    for i in $(seq 1 100); do
        python3 -c 'import json, sys
p = json.load(open(sys.argv[1]))["supervisor"]["root_pid"]
sys.exit(1) if p <= 0 else print(p)' "$STATE/tx/$1/meta.json" 2> /dev/null && return 0
        sleep 0.2
    done
    echo "tn_root: no root pid in $STATE/tx/$1/meta.json after 20 s" >&2
    return 1
}
# A session newer than the one before the last client (tn_settle) has a
# watcher record.
tn_watching() { local t; t=$(tn_newtx); [ -n "$t" ] && [ "$t" != "${TN_PREV:-}" ] && grep -q '"type":"watcher"' "$STATE/tx/$t/try.jsonl" 2> /dev/null; }

tn_down() {
    [ -n "${TN_DIR:-}" ] || return 0
    local f
    for f in "$TN_DIR"/*.keeper "$TN_DIR"/*.pid; do [ -f "$f" ] && kill "$(cat "$f")" 2> /dev/null || true; done
    [ -z "${TN_UNIT:-}" ] || systemctl stop "$TN_UNIT" 2> /dev/null || true
    # Every process still in the namespace (logins, sessions).
    ip netns pids $TN_NS 2> /dev/null | xargs -r kill -9 2> /dev/null
    ip netns del $TN_NS 2> /dev/null || true
    ip link del ${TN_NS}h 2> /dev/null || true
    true
}

tn_newtx() { hg_newtx; }
tn_unit() { echo "hostgraph-try-$(echo "$1" | tail -c 7).service"; }
tn_wait() { # SECS WHAT CMD...: until CMD succeeds
    local secs=$1 what=$2 i=0; shift 2
    until "$@"; do i=$((i + 1)); [ $i -lt $((secs * 10)) ] || die "$what"; sleep 0.1; done
}
tn_rec() { grep -c "\"type\":\"$2\"" "$STATE/tx/$1/try.jsonl" 2> /dev/null || true; }
tn_journal() { journalctl --sync 2> /dev/null; journalctl -u "$(tn_unit "$1")" -o cat --no-pager; }
# Armed markers of this scenario: their watchers stopped, removed.
tn_disarm() {
    local m
    for m in /var/lib/hostgraph/armed/*; do
        grep -q "^state_dir=$STATE\$" "$m" 2> /dev/null || continue
        systemctl stop "hostgraph-try-$(basename "$m" | tail -c 7).service" 2> /dev/null
        rm -f "$m"
    done
}
