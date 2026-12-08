# mknod and mknodat (FIFOs) are recorded as create with the node kind.
source "$E2E/lib.sh"
setup mknod
hg -- "$H" mknod-fifo "$E/fifo1" "$E/fifo2"
pycheck <<'PY'
E = env('E')
a = tx.one(op='create', path=f'{E}/fifo1', sys='mknodat')
b = tx.one(op='create', path=f'{E}/fifo2', sys='mknod')
assert a['node'] == 'fifo' and b['node'] == 'fifo' and a['new_mode'] == 0o640
PY
