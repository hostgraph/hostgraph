# Mutations that were logged but whose syscall then failed (ENOTEMPTY,
# ENOENT, EPERM on an immutable directory, EEXIST) roll back cleanly: their
# steps are found already done or their objects never appeared.
source "$E2E/lib.sh"
setup rb-failed-syscall
D=$E/t
mkdir -p "$D/sub" "$D/locked"
printf 'f\n' > "$D/f"
printf 'x\n' > "$D/sub/x"
printf 'k\n' > "$D/locked/k"
chattr +i "$D/locked"
touch -d '2021-01-02 03:04:05' "$D/f" "$D/sub/x"
CLEANUP_HOOK="chattr -i '$D/locked'"
rbcheck "$D" "rmdir $D/sub || true
mv $D/f $D/nodir/f || true
printf x > $D/locked/new || true
rm $D/locked/k || true
mkdir $D/sub || true
printf y >> $D/f"
grep -q 'identity unknown' "$S/rb.out" || { cat "$S/rb.out"; die "the create that failed is not reported"; }
cat "$S/rb.out"
