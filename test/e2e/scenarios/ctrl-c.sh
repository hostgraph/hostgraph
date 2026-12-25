# Ctrl-C on the terminal reaches the session command (it has the signal
# dispositions hostgraph was started with), while the supervisor, which ignores
# SIGINT only after the clone, finishes normally.
source "$E2E/lib.sh"
setup ctrl-c
python3 - <<'PY'
import os, pty, select, sys, time
hg, state = os.environ['HG_BIN'], os.environ['STATE']
pid, fd = pty.fork()
if pid == 0:
    os.execv(hg, [hg, 'trace', '--state-dir', state, '--', 'sh', '-c', 'echo started; sleep 30; echo not-interrupted'])
buf = b''
deadline = time.time() + 10
while b'started' not in buf and time.time() < deadline:
    r, _, _ = select.select([fd], [], [], 0.2)
    if r:
        buf += os.read(fd, 4096)
assert b'started' in buf, buf
time.sleep(0.5)
os.write(fd, b'\x03')   # VINTR: SIGINT to the foreground process group
t0 = time.time()
while True:
    r, _, _ = select.select([fd], [], [], 0.2)
    if r:
        try:
            buf += os.read(fd, 4096)
        except OSError:
            break
    done, status = os.waitpid(pid, os.WNOHANG)
    if done:
        break
    assert time.time() - t0 < 10, 'session did not stop on Ctrl-C'
if not done:
    _, status = os.waitpid(pid, 0)
code = os.waitstatus_to_exitcode(status)
print('exit', code, buf)
assert code == 130, code
assert b'not-interrupted' not in buf
PY
pycheck <<'PY'
assert tx.meta['status'] == 'finished' and tx.meta['exit_code'] == 130, tx.meta
PY
