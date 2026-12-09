# Lost terminal (SSH drop): the supervisor survives the hangup, the shell
# exits, the session is finished with end_reason "hangup" and its events are
# complete.
source "$E2E/lib.sh"
setup begin-hangup
shell_home
ptyrun <<'PY'
import time
p = begin()
p.expect(PROMPT)
run(p, f"echo a > {S}/f1")
p.close()
deadline = time.time() + 15
while True:
    t = txdirs()[-1]
    m = meta(t)
    if m["status"] == "finished":
        break
    assert time.time() < deadline, m
    time.sleep(0.2)
assert m["end_reason"] == "hangup", m
ev = events(t)
assert [e for e in ev if e["op"] == "create" and e["path"] == f"{S}/f1"]
st = p.wait()
print("ok")
PY
