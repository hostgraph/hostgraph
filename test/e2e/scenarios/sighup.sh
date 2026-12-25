# A lost SSH session: SIGHUP to the supervisor's process group. The
# supervisor survives, keeps recording, and finalizes a valid log.
#  1. a session that ignores SIGHUP keeps running and its later writes are captured;
#  2. a session that does not ignore it dies (129); the supervisor still finishes;
#  3. the same when only the supervisor gets it (sudo-rs): it passes it on;
#  4. started with SIGHUP ignored (nohup), it passes nothing on.
source "$E2E/lib.sh"
setup sighup
python3 - <<'PY'
import os, signal, subprocess, time
hg, state, E = os.environ['HG_BIN'], os.environ['STATE'], os.environ['E']

def run(script, expect, alone=False, nohup=False):
    out = open(os.environ['S'] + '/out', 'wb')
    p = subprocess.Popen([hg, 'trace', '--state-dir', state, '--', 'sh', '-c', script],
                         stdout=out, stderr=subprocess.STDOUT, start_new_session=True,
                         preexec_fn=(lambda: signal.signal(signal.SIGHUP, signal.SIG_IGN)) if nohup else None)
    deadline = time.time() + 10
    while b'started' not in open(os.environ['S'] + '/out', 'rb').read():
        assert time.time() < deadline and p.poll() is None, 'session did not start'
        time.sleep(0.05)
    (os.kill if alone else os.killpg)(p.pid, signal.SIGHUP)   # pgid == supervisor pid (new session)
    code = p.wait(timeout=20)
    print(script, '->', code)
    assert code == expect, (code, open(os.environ['S'] + '/out').read())

run(f'trap "" HUP; echo started; sleep 1; echo after-hup > {E}/after', 0)
assert open(f'{E}/after').read() == 'after-hup\n'
run(f'echo started; sleep 5; echo never > {E}/never', 129)
run(f'echo started; sleep 5; echo never > {E}/never', 129, alone=True)
assert not os.path.exists(f'{E}/never')
run(f'echo started; sleep 1; echo nohup > {E}/nohup', 0, alone=True, nohup=True)
assert open(f'{E}/nohup').read() == 'nohup\n'
PY
python3 - "$STATE" "$E" <<'PY'
import os, sys
sys.path.insert(0, os.environ['E2E'])
from hgcheck import Tx
txs = sorted(os.listdir(sys.argv[1] + '/tx'))
a, b = Tx(sys.argv[1] + '/tx/' + txs[0]), Tx(sys.argv[1] + '/tx/' + txs[1])
assert a.one(op='create', path=sys.argv[2] + '/after')['before'] is None
assert a.meta['status'] == 'finished' and a.meta['exit_code'] == 0
assert b.meta['status'] == 'finished' and b.meta['exit_code'] == 129
c, d = Tx(sys.argv[1] + '/tx/' + txs[2]), Tx(sys.argv[1] + '/tx/' + txs[3])
assert c.meta['exit_code'] == 129 and c.meta['end_reason'] == 'hangup', c.meta
assert d.meta['exit_code'] == 0 and d.meta['end_reason'] == 'exit', d.meta
print('sighup ok')
PY
