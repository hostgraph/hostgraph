# AppArmor-confined binaries exec and work inside a root session (we skip
# NO_NEW_PRIVS when the supervisor has CAP_SYS_ADMIN, see meta.json).
source "$E2E/lib.sh"
setup apparmor-exec
command -v aa-status >/dev/null && aa-status --enabled 2>/dev/null || skip "AppArmor not enabled"
aa-status 2>/dev/null | grep -qx '   /usr/bin/man' || skip "no enforce-mode profile for /usr/bin/man"
since=$(date '+%Y-%m-%d %H:%M:%S')
MANPAGER=cat PAGER=cat MANWIDTH=80 hg -- man ls > "$S/man.out"
[ "$(wc -c < "$S/man.out")" -gt 1000 ] || die "man produced no page"
denied=$(journalctl -k --since "$since" --no-pager 2>/dev/null | grep 'apparmor="DENIED"' | grep -E 'profile="(/usr/bin/man|man_)' || true)
[ -z "$denied" ] || die "AppArmor denials: $denied"
pycheck <<'PY'
assert tx.first(op='exec', path='/usr/bin/man')
assert tx.meta['supervisor']['no_new_privs'] is False
PY
