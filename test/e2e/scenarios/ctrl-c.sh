# Ctrl-C on the terminal reaches the session command (it has the signal
# dispositions hostgraph was started with), while the supervisor, which ignores
# SIGINT only after the clone, finishes normally.
source "$E2E/lib.sh"
setup ctrl-c
ptyrun <<'PY'
import time
p = Pty([HG, 'trace', '--state-dir', STATE, '--', 'sh', '-c', 'echo started; sleep 30; echo not-interrupted'], env=ENV, timeout=10)
p.expect('started')
time.sleep(0.5)
p.send('\x03')   # VINTR: SIGINT to the foreground process group
code = p.wait()
print('exit', code, p.transcript())
assert code == 130, code
assert 'not-interrupted' not in p.transcript()
PY
pycheck <<'PY'
assert tx.meta['status'] == 'finished' and tx.meta['exit_code'] == 130, tx.meta
PY
