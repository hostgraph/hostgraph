# `hostgraph end` ends a shell that ignores SIGHUP too (a dash started with
# SIGHUP ignored, as under nohup): it is hung up, and killed after 10 s. The
# supervisor does not wait for that: the shell's writes in between are
# recorded. end_reason is "end".
source "$E2E/lib.sh"
setup begin-end-dash
shell_home
ptyrun <<'PY'
import time
p = Pty(["/bin/sh", "-c", 'trap "" HUP; exec "$0" begin --state-dir "$1"', HG, STATE], env=dict(ENV, SHELL="/bin/sh"), cwd=S)
SHP = r"\[hgr [0-9a-f]{6}\] # "
p.expect(SHP)
p.line("hostgraph end")
t0 = time.monotonic()
p.expect(r"hostgraph: ending session [0-9a-f]{6}")
p.expect(SHP)
time.sleep(2)
run(p, f"echo between > {S}/between", SHP)
assert time.monotonic() - t0 < 9, "the shell did not go on"
p.expect(r"ended \(end\)", timeout=20)
took = time.monotonic() - t0
assert 9 < took < 14, took
p.wait()
t = txdirs()[-1]
m = meta(t)
assert m["end_reason"] == "end" and m["status"] == "finished", m
assert [e for e in events(t) if e["op"] == "create" and e["path"] == f"{S}/between"]
print("ok: ended after %.1f s" % took)
PY
