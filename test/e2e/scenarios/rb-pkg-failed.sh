# The outcome rule's other half (D24): an extraction step that fails
# with an error of the machine is a failed step. At boot it blocks the
# reboot: the rollback is interrupted there, the marker is removed,
# needs_person says exit_code=1, exit 1 (docs/rollback.md -> A pending
# run that stops: a failed step interrupts; reason=failed, exit 4, is a
# unit action that failed);
# a.bin is left as the session left it, no temp file. A person's
# `hostgraph rollback TX` then finishes it. Legs:
#   eio      failpoint boot-ext-eio: the read of the kept .deb (binary)
#   enospc   failpoint boot-ext-enospc: the step's temp write (binary)
#   full     a real ENOSPC: members/ on a full tmpfs in a private mount
#            namespace while the member is staged (binary, then
#            rollback.sh --pending --at-boot)
# Each leg's rollback starts in a boot after the session's (fakeboot),
# is killed after its first step's WAL event, and resumes at "boot"
# (recover --boot, then --late, no-reboot).
source "$E2E/lib.sh"
setup rb-pkg-failed
pkg_setup
source "$E2E/cases/pkg-member.sh"
member_build failed
fakeboot() {
python3 - "$STATE/tx/$1/meta.json" <<'PY'
import json, sys
p = sys.argv[1]; m = json.load(open(p))
m['host']['boot_id'] = '00000000-0000-0000-0000-0000000000aa'
json.dump(m, open(p, 'w'))
PY
}
# full CMD...: CMD with the session's members/ on a full tmpfs.
full() {
    mkdir -p "$STATE/tx/$TX/members"
    unshare -m sh -c 'mount -t tmpfs -o size=64k tmpfs "$1" && { dd if=/dev/zero of="$1/fill" bs=4k count=64 2>/dev/null; true; } && shift && exec "$@"' sh "$STATE/tx/$TX/members" "$@"
}
notemps() {
    ls -A "$D" | grep -q '^\.hostgraph-rb-' && die "$1: a temp file is left in $D"
    ls -A "$STATE/tx/$TX/members" 2>/dev/null | grep -q '^\.stage-' && die "$1: a staging directory is left"
    true
}
start() { # LEG [FAILPOINT]: the session, its rollback killed after its first step's WAL event
    member_install
    member_session
    after=$(sha "$D/a.bin")
    fakeboot "$TX"
    rc=0
    rb "$TX" --unattended expired --test-crash-at after-wal:0 ${2:+--test-crash-at $2} > "$S/rb.out" 2>&1 || rc=$?
    [ $rc = 137 ] || { cat "$S/rb.out"; die "$1: rollback exit $rc, want the kill (137)"; }
    M=$(grep -lx "rolls_back=$TX" /var/lib/hostgraph/pending/* | head -n 1)
    RID=$(basename "$M")
    "$HG_BIN" recover --boot --test-crash-at no-reboot > "$S/early.out" 2>&1 || true
    grep -q 'package files from kept .debs are put back in the late part' "$S/early.out" || { cat "$S/early.out"; die "$1: the early part did not leave a.bin to the late part"; }
}
stopped() { # LEG OUT RC: the late part stopped on the failed step
    [ $3 = 1 ] || { cat "$2"; die "$1: exit $3, want 1"; }
    [ ! -e "$M" ] || { cat "$2"; die "$1: the marker is left"; }
    grep -qx 'exit_code=1' "$STATE/tx/$RID/needs_person" 2>/dev/null || { cat "$2" "$STATE/tx/$RID/needs_person"; die "$1: needs_person is not exit_code=1"; }
    "$HG_BIN" list --state-dir "$STATE" | grep "^${RID##*-} " | grep -q ' needs_person ' || { "$HG_BIN" list --state-dir "$STATE"; die "$1: list does not show needs_person"; }
    ! grep -q "test: the reboot is not requested" "$2" || { cat "$2"; die "$1: a reboot was wanted after a failed step"; }
    [ "$(sha "$D/a.bin")" = "$after" ] || die "$1: a.bin changed"
    notemps "$1"
}
finish() { # LEG: a person's rollback finishes it
    rc=0
    rb "$TX" > "$S/person.out" 2>&1 || rc=$?
    [ $rc = 0 ] || { cat "$S/person.out"; die "$1: the person's rollback exit $rc"; }
    grep -qx "  $D/a.bin  (hostgraph-testpkg 1.0)" "$S/person.out" || { cat "$S/person.out"; die "$1: a.bin not from the package archive"; }
    cp "$S/person.out" "$S/rb.out"
    member_back binary
    notemps "$1, after the person's rollback"
    # needs_person stays as the record; `list` no longer shows it.
    "$HG_BIN" list --state-dir "$STATE" | grep "^${RID##*-} " | grep -q ' finished ' || { "$HG_BIN" list --state-dir "$STATE"; die "$1: list does not show the rollback finished"; }
    dpkg --purge hostgraph-testpkg > /dev/null
}

for leg in eio enospc; do
    start $leg boot-ext-$leg
    rc=0
    "$HG_BIN" recover --late --test-crash-at no-reboot > "$S/late.out" 2>&1 || rc=$?
    cat "$S/late.out"
    case $leg in
    eio) grep -q "reading the kept .deb debs/hostgraph-testpkg_1.0_all.deb failed (errno 5)" "$S/late.out" ;;
    enospc) grep -q "write temp file: errno 28" "$S/late.out" ;;
    esac || die "$leg: the error is not reported"
    stopped $leg "$S/late.out" $rc
    finish $leg
done

# A real ENOSPC: the binary.
start full-binary
rc=0
full "$HG_BIN" recover --late --test-crash-at no-reboot > "$S/late.out" 2>&1 || rc=$?
cat "$S/late.out"
grep -q "staging .* from the kept .deb failed" "$S/late.out" || die "full-binary: the error is not reported"
stopped full-binary "$S/late.out" $rc
finish full-binary

# A real ENOSPC: rollback.sh --pending --at-boot (the late unit's run
# without the binary).
start full-sh
rb "$TX" --script > /dev/null 2>&1 || die "full-sh: rollback --script"
SH=$(sed -n 's/^rollback_sh=//p' "$M")
rc=0
full sh "$SH" --pending "$M" --at-boot > "$S/sh.out" 2>&1 || rc=$?
cat "$S/sh.out"
# ENOSPC on the first write into members/ (the stage list, or tar's).
grep -q "a.bin .*\[FAILED: \(cannot write .*/members/\.stage-\|staging from the kept .deb failed: .*No space left on device\)" "$S/sh.out" || die "full-sh: the error is not reported"
stopped full-sh "$S/sh.out" $rc
finish full-sh
echo "rb-pkg-failed ok"
