# Writes to procfs/sysfs files. A kernel parameter (/proc/sys) is op
# sysctl with its value before; any other procfs file cannot be saved and
# is recorded as uncaptured. Both write the current value back, so
# nothing changes.
source "$E2E/lib.sh"
setup pseudo-fs
hg -- sh -c 'v=$(cat /proc/sys/vm/swappiness); echo $v > /proc/sys/vm/swappiness; c=$(cat /proc/$$/comm); echo $c > /proc/$$/comm; echo x > /dev/null'
pycheck <<'PY'
u = tx.one(op='sysctl', path='/proc/sys/vm/swappiness')
assert u['key'] == 'vm.swappiness' and u['value_before'] == open('/proc/sys/vm/swappiness').read().strip(), u
f = tx.one(op='final', path='/proc/sys/vm/swappiness')
assert f['key'] == 'vm.swappiness' and f['value'] == u['value_before'], f
c = [e for e in tx.events if e['op'] == 'uncaptured' and e.get('path', '').endswith('/comm')]
assert len(c) == 1 and c[0]['for'] == 'truncate' and 'proc' in c[0]['reason'], c
tx.none(path='/dev/null')
PY
