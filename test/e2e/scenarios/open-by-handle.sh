# open_by_handle_at with write flags: no path in the syscall, the supervisor
# resolves the handle itself and saves the file.
source "$E2E/lib.sh"
setup open-by-handle
printf 'before handle\n' > "$E/f"
export H0=$(sha "$E/f")
hg -- "$H" handle-write "$E/f" after
[ "$(cat "$E/f")" = after ] || die "write through handle failed"
pycheck <<'PY'
t = tx.one(op='truncate', path=env('E') + '/f', sys='open_by_handle_at')
tx.assert_saved(t['before'], env('H0'))
PY
