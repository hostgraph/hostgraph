# Every way to set file times (utime, utimes, futimesat, utimensat with a
# path, an fd and AT_SYMLINK_NOFOLLOW): one `utimes` event each, with the
# requested times ("now", "omit" or sec.nsec), the original times in
# `before`, the object's identity, and the times at session end in `final`.
source "$E2E/lib.sh"
setup utimes
for i in 1 2 3 4 5 6 7; do printf 't%s\n' "$i" > "$E/t$i"; done
ln -s t1 "$E/lnk"
export H1=$(sha "$E/t1")   # before setting the times: reading updates atime
touch -d @100 "$E"/t?
touch -h -d @100 "$E/lnk"
hg -- "$H" utimes-all "$E"
pycheck <<'PY'
E = env('E')
def u(name, sys_, at, mt):
    e = tx.one(op='utimes', path=f'{E}/{name}')
    assert e['sys'] == sys_, e
    assert e.get('new_atime') == at and e.get('new_mtime') == mt, e
    assert e['before']['mtime'] == '100.000000000', e
    assert e['id']['ino'] == e['before']['ino'], e
    return e
e = u('t1', 'utime', '1000.000000000', '2000.000000000')
tx.assert_saved(e['before'], env('H1'))
assert e['before']['atime'] == '100.000000000' and 'ctime' in e['before'], e
u('t2', 'utime', 'now', 'now')
u('t3', 'utimes', '3000.000005000', '4000.000006000')
u('t4', 'futimesat', 'now', 'now')
u('t5', 'utimensat', 'omit', '6000.000000007')
u('t6', 'utimensat', 'now', 'now')
u('t7', 'futimesat', '7000.000000000', '7001.000000000')
l = u('lnk', 'utimensat', '8000.000000000', '9000.000000000')
assert l['before']['kind'] == 'symlink' and l['before']['link'] == 't1', l
assert tx.final(f'{E}/t1')['mtime'] == '2000.000000000'
assert tx.final(f'{E}/t5')['mtime'] == '6000.000000007'
assert tx.final(f'{E}/lnk')['mtime'] == '9000.000000000'
assert tx.final(f'{E}/lnk')['kind'] == 'symlink'
PY
"$HG_BIN" show --state-dir "$STATE" "$(basename "$(txdir)")" --all > "$S/show.txt"
grep -q 't1' "$S/show.txt" || die "show does not list t1"
# Capturing an original and the final pass read the file with O_NOATIME:
# atime 100 <= mtime 100 would make any other read update it (relatime).
printf 'eight\n' > "$E/t8"
touch -d @100 "$E/t8"
hg -- chmod 600 "$E/t8"
[ "$(stat -c %X "$E/t8")" = 100 ] || die "capture changed the atime of t8: $(stat -c %X "$E/t8")"
pycheck <<'PY'
p = env('E') + '/t8'
e = tx.one(op='chmod', path=p)
assert e['before']['sha256'] and e['before']['atime'] == '100.000000000', e
assert tx.final(p)['atime'] == '100.000000000' and tx.final(p)['sha256'], tx.final(p)
PY
