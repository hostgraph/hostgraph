# The control socket answers only processes inside the session's cgroup
# (a safety check, not enforcement): a caller outside gets an error and no
# checkpoint is recorded.
source "$E2E/lib.sh"
setup control-peer
shell_home
ptyrun <<'PY'
import socket
p = begin()
m = p.expect(r"session (\S+) started")
txid = m.group(1).decode()
p.expect(PROMPT)
s = socket.socket(socket.AF_UNIX, socket.SOCK_SEQPACKET)
s.connect("\0hostgraph/" + txid)
s.send(b"checkpoint\nx")
r = s.recv(4096)
s.close()
assert r.startswith(b"err ") and b"not in this session" in r, r
p.line("exit")
assert p.wait() == 0
t = txdirs()[-1]
assert not [e for e in events(t) if e["op"] == "checkpoint"]
assert meta(t)["checkpoints"] == 0
print("ok")
PY
