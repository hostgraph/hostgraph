# file_setattr (6.17+): sets inode flags (here FS_XFLAG_NODUMP). Skipped on
# older kernels.
source "$E2E/lib.sh"
setup file-setattr
printf 'x\n' > "$E/f"
export H0=$(sha "$E/f")
hg -- "$H" file-setattr "$E/f" || { rc=$?; [ $rc = 77 ] && skip "file_setattr not in this kernel"; exit $rc; }
lsattr "$E/f" | grep -q d || die "nodump flag not set"
pycheck <<'PY'
s = tx.one(op='setattr', path=env('E') + '/f', sys='file_setattr')
tx.assert_saved(s['before'], env('H0'))
PY
