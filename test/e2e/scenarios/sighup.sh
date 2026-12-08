# A lost SSH session: SIGHUP to the supervisor's process group. The
# supervisor survives, keeps recording, and finalizes a valid log.
#  1. a session that ignores SIGHUP keeps running and its later writes are captured;
#  2. a session that does not ignore it dies (129); the supervisor still finishes.
source "$E2E/lib.sh"
setup sighup
python3 - <<'PY'
import os, signal, subprocess, time
hg, state, E = os.environ['HG_BIN'], os.environ['STATE'], os.environ['E']

def run(script, expect):
    out = open(os.environ['S'] + '/out', 'wb')
    p = subprocess.Popen([hg, 'trace', '--state-dir', state, '--', 'sh', '-c', script],
                         stdout=out, stderr=subprocess.STDOUT, start_new_session=True)
    deadline = time.time() + 10
    while b'started' not in open(os.environ['S'] + '/out', 'rb').read():
        assert time.time() < deadline and p.poll() is None, 'session did not start'
        time.sleep(0.05)
    os.killpg(p.pid, signal.SIGHUP)   # pgid == supervisor pid (new session)
    code = p.wait(timeout=20)
    print(script, '->', code)
    assert code == expect, (code, open(os.environ['S'] + '/out').read())

run(f'trap "" HUP; echo started; sleep 1; echo after-hup > {E}/after', 0)
assert open(f'{E}/after').read() == 'after-hup\n'
run(f'echo started; sleep 5; echo never > {E}/never', 129)
assert not os.path.exists(f'{E}/never')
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
print('sighup ok')
PY
