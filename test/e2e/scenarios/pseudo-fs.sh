# Writes to procfs/sysfs files: content cannot be saved, recorded as
# uncaptured. Writes the current value back, so nothing changes.
source "$E2E/lib.sh"
setup pseudo-fs
hg -- sh -c 'v=$(cat /proc/sys/vm/swappiness); echo $v > /proc/sys/vm/swappiness; echo x > /dev/null'
pycheck <<'PY'
u = tx.one(op='uncaptured', path='/proc/sys/vm/swappiness')
assert u['for'] == 'truncate' and 'proc' in u['reason'], u
tx.none(path='/dev/null')
PY
