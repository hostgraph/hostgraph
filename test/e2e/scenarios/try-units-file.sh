# An expired `try` that wrote a full unit file over a socket's (docs/rollback.md
# -> Units, "Three questions"): `hostgraph try -- sh -c "... > /etc/systemd/
# system/x.socket (another port); daemon-reload; restart x.socket"`, not
# confirmed. After the unattended rollback the old port listens and answers,
# the new one does not; a connection opened before the session is alive.
# The test socket is on 127.0.0.1, with a service that forks per connection
# (as sshd does); the machine's own ssh is not the subject.
source "$E2E/lib.sh"
setup try-units-file
[ "$(cat /proc/1/comm)" = systemd ] || skip "try needs systemd as PID 1"
source "$E2E/trynet.sh"
U=hgt-tuf
UD=/etc/systemd/system
LD=/usr/lib/systemd/system
P0=2263
P1=2264
tuf_gone() {
    exec 7>&- 2> /dev/null || true
    systemctl stop $U.socket $U.service > /dev/null 2>&1 || true
    systemctl kill -s KILL $U.service > /dev/null 2>&1 || true
    rm -f $UD/$U.socket $LD/$U.socket $LD/$U.service
    systemctl daemon-reload || true
    systemctl reset-failed $U.socket $U.service > /dev/null 2>&1 || true
    pkill -KILL -f "^/usr/bin/python3 $S/answer" || true
}
CLEANUP_HOOK='tn_disarm; tuf_gone'
tn_up 29
cat > "$S/answer" <<'PY'
#!/usr/bin/python3
import os, signal, socket
signal.signal(signal.SIGCHLD, signal.SIG_IGN)
s = socket.socket(fileno=3)
while True:
    c, _ = s.accept()
    if os.fork(): c.close(); continue
    s.close()
    for l in c.makefile("rw"): c.sendall(f"{l.strip()} {os.getpid()}\n".encode())
    os._exit(0)
PY
chmod +x "$S/answer"
sock() { printf '[Unit]\nDescription=Hostgraph e2e socket\nBefore=%s.service\n[Socket]\nListenStream=127.0.0.1:%s\n' $U "$1"; }
sock $P0 > $LD/$U.socket
sock $P1 > "$S/new.socket"
printf '[Unit]\nDescription=Hostgraph e2e server\nRequires=%s.socket\nStartLimitIntervalSec=0\n[Service]\nExecStart=%s\nKillMode=process\n' $U "$S/answer" > $LD/$U.service
systemctl daemon-reload
systemctl start $U.socket
listens() { ss -Hltn "sport = :$1" | qgrep .; }
exec 7<> /dev/tcp/127.0.0.1/$P0
say() { echo "$1" >&7; read -r -t 5 l <&7 || die "the held connection does not answer ($1)"; echo "$l"; }
A=$(say one)

tn_ssh "$TN_TRY --state-dir $STATE --test-confirm-ms 4000 -- sh -c 'cat $S/new.socket > $UD/$U.socket; systemctl daemon-reload; systemctl restart $U.socket'" > "$S/try.out" 2>&1 || { cat "$S/try.out"; die "try failed"; }
TX=$(tn_newtx)
listens $P1 && ! listens $P0 || die "the session's socket does not listen on its port"
tn_wait 60 "not rolled back" grep -q '"type":"rolled_back"' "$STATE/tx/$TX/try.jsonl"
tn_journal "$TX" | grep "units:" | sed 's/^/    /' || true
grep -q '"type":"rolled_back".*"exit_code":0' "$STATE/tx/$TX/try.jsonl" || die "rolled_back: $(grep rolled_back "$STATE/tx/$TX/try.jsonl")"
[ ! -e $UD/$U.socket ] || die "the session's file is left"
listens $P0 || die "nothing listens on the port from before"
! listens $P1 || die "the session's port listens"
B=$(say two)
[ "${A#* }" = "${B#* }" ] || die "another process answers: $A, $B"
python3 -c 'import socket,sys; s=socket.create_connection(("127.0.0.1", int(sys.argv[1])), 5); s.sendall(b"new\n"); assert s.recv(99).startswith(b"new ")' $P0 || die "a new connection gets no answer"
tn_wait 10 "the marker stays" test ! -e "/var/lib/hostgraph/armed/$TX"
echo "try-units-file: ok"
