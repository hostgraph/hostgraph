# A checkpoint starts a new capture interval (phase 2, D2): the first touch
# of a path after it records `before` again (its state at the checkpoint),
# and a file held open for writing across the checkpoint gets a `held`
# event with its content saved at that moment.
source "$E2E/lib.sh"
setup checkpoint-recapture
shell_home
printf 'zero\n' > "$E/f"
printf 'h0\n' > "$E/held"
ptyrun <<'PY'
p = begin()
p.expect(PROMPT)
run(p, f"echo one > {E}/f")
run(p, f"exec 7>>{E}/held")
run(p, "echo h1 >&7")
p.line("hostgraph checkpoint cp1")
p.expect('checkpoint 1 "cp1"')
p.expect(PROMPT)
run(p, f"echo two > {E}/f")
run(p, "echo h2 >&7")
run(p, "exec 7>&-")
p.line("exit 0")
assert p.wait() == 0
print("session ok")
PY
pycheck <<'PY'
import hashlib
E = env('E')
H = lambda s: hashlib.sha256(s).hexdigest()
cp = tx.one(op='checkpoint')
fs = [e for e in tx.events if e.get('path') == f'{E}/f' and e['op'] not in ('final',)]
first = [e for e in fs if 'prior' not in e]
assert len(first) == 2, fs
tx.assert_saved(first[0]['before'], H(b'zero\n'))
assert first[0]['seq'] < cp['seq'] < first[1]['seq']
tx.assert_saved(first[1]['before'], H(b'one\n'))
h = tx.one(op='held', path=f'{E}/held')
assert h['seq'] > cp['seq'] and h['fd'] == 7, h
tx.assert_saved(h['before'], H(b'h0\nh1\n'))
assert h['id']['ino'] == h['before']['ino']
assert tx.final(f'{E}/f')['sha256'] == H(b'two\n')
assert tx.final(f'{E}/held')['sha256'] == H(b'h0\nh1\nh2\n')
PY
