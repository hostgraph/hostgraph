# rollback.sh (phase 2, step 5; invariant 4): every rb-ops, rb-dirrename
# and rb-hardlink case rolled back by the transaction's generated script instead of the
# binary, with hostgraph out of PATH; the tree must be as before, which is
# what the binary leaves (rb-ops, rb-dirrename). Each script passes `dash
# -n`, runs under dash (rb-ops) or bash (rb-dirrename), and runs a second
# time, changing nothing. Then: names with quotes, spaces, a newline and
# glob characters; grouped reads and writes with odd names (newline,
# backslash, leading dash, not UTF-8) and a file removed while a group is
# read; forced over a file made immutable after the session; the
# exchange without `exch`; a crashed session
# (`rollback TX --script`); conflicts (exit 3, nothing changed;
# --skip-conflicts; --force); the pending-marker refusal and --pending; no
# getfattr/setfattr/lsattr/chattr; a stat that cannot print nanoseconds
# (directory times left alone, and said so).
source "$E2E/lib.sh"
setup rb-script
MARKER=/var/lib/hostgraph/pending/rb-script-test
CLEANUP_HOOK="rm -f $MARKER; grep -l \"^state_dir=$S/\" /var/lib/hostgraph/pending/* 2>/dev/null | xargs -r rm -f; for c in /sys/fs/cgroup/hostgraph/*/; do [ -d \"\$c\" ] && echo 1 > \"\$c/cgroup.kill\" 2>/dev/null; sleep 0.2; rmdir \"\$c\" 2>/dev/null; done"
command -v getfattr >/dev/null && command -v setfattr >/dev/null || die "getfattr/setfattr missing (test/machines/provision.sh installs attr)"

# mkbin DIR [COMMAND...]: a PATH directory with every command of the usual
# ones except hostgraph's and the ones named.
mkbin() {
    local dir=$1 d c n
    shift
    rm -rf "$dir"
    mkdir -p "$dir"
    for d in /usr/local/sbin /usr/local/bin /usr/sbin /usr/bin /sbin /bin; do
        for c in "$d"/*; do
            [ -e "$c" ] || continue
            n=${c##*/}
            [ -e "$dir/$n" ] && continue
            case " hostgraph hgr hg-testhelper $* " in *" $n "*) continue ;; esac
            ln -s "$c" "$dir/$n"
        done
    done
}
mkbin "$S/bin"
BIN=$S/bin
SH=dash

# rbsh TX [ARGS...]: run TX's rollback.sh as a fresh root shell would,
# without hostgraph (RBENV: more environment, e.g. TZ); output in
# $S/sh.out, exit status in RC.
RBENV=
rbsh() {
    local tx=$1 f
    shift
    RC=0
    f=$STATE/tx/$tx/rollback.sh
    # A pending rollback's own script, as its marker names it.
    [ "${1:-}" != --pending ] || f=$(sed -n 's/^rollback_sh=//p' "$2")
    # shellcheck disable=SC2086
    env -i PATH="$BIN" $RBENV "$SH" "$f" "$@" > "$S/sh.out" 2>&1 || RC=$?
}

# scheck DIR CMD: CMD in a session, then its rollback.sh twice.
scheck() {
    local dir=$1 cmd=$2 tx
    treefp "$dir" > "$S/before.fp"
    hg -- bash -c "$cmd" || die "session [$cmd] failed"
    tx=$(basename "$(txdir)")
    [ -x "$STATE/tx/$tx/rollback.sh" ] || die "no executable rollback.sh after [$cmd]"
    dash -n "$STATE/tx/$tx/rollback.sh" || die "dash -n rejects the rollback.sh of [$cmd]"
    rbsh "$tx"
    cp "$S/sh.out" "$S/sh1.out"
    if [ $RC != 0 ]; then cat "$S/sh.out"; die "rollback.sh of [$cmd]: exit $RC"; fi
    if ! treefp "$dir" | diff "$S/before.fp" - >&2; then
        cat "$S/sh.out"
        die "tree differs after rollback.sh of [$cmd]"
    fi
    # Again: changes nothing. (Usually "nothing to do"; a chain of moves
    # of one directory, e.g. d -> e -> d, is replayed again, to no effect.)
    rbsh "$tx"
    if [ $RC != 0 ]; then cat "$S/sh.out"; die "second run of the rollback.sh of [$cmd]: exit $RC"; fi
    if ! treefp "$dir" | diff "$S/before.fp" - >&2; then
        cat "$S/sh.out"
        die "tree differs after the second run of the rollback.sh of [$cmd]"
    fi
    LAST_TX=$tx
}

case_() {
    base
    echo "--- $1"
    scheck "$D" "$1"
}
D=$E/ops
source "$E2E/cases/rb-ops.sh"
# Both case files define base; keep rb-ops' for the cases below.
eval "base_ops() $(declare -f base | tail -n +2)"
SH=bash
D=$E/dirs
source "$E2E/cases/rb-dirrename.sh"
SH=dash
case_() {
    base
    echo "--- $1"
    scheck "$D" "$1"
    [ -z "${2:-}" ] || linked "$D" $2
}
D=$E/hard
LINKS_OUT=$S/sh1.out
source "$E2E/cases/rb-hardlink.sh"

echo "--- path classes: a file moved into a cache tree comes back, the cache stays"
# The moved file's `final` is record-only (class of its end path: no
# content hash); rollback.sh moves it back judged by its stat fields.
C=/var/cache/hg-e2e-rb-script
CLEANUP_HOOK="$CLEANUP_HOOK; rm -rf $C"
D=$E/cls
rm -rf "$D" "$C"
mkdir -p "$D" "$C"
printf 'conf\n' > "$D/conf"
printf 'c0\n' > "$C/old"
scheck "$D" "printf y >> $D/conf; mv $D/conf $C/conf; printf c1 > $C/old"
[ ! -e "$C/conf" ] || die "rollback.sh left the moved file in the cache tree"
[ "$(cat "$C/old")" = c1 ] || die "rollback.sh restored a cache file"
rm -rf "$C"

echo "--- names with quotes, spaces, a newline, glob characters"
D=$E/names
rm -rf "$D"
mkdir -p "$D"
python3 - "$D" <<'EOF'
import os, sys
d = sys.argv[1]
for n in ["it's", "a b", "nl\nx", "gl*b", "do$ll", "-dash", "b\\s"]:
    with open(os.path.join(d, n), "w") as f:
        f.write(n + "\n")
os.mkdir(os.path.join(d, "d'ir"))
with open(os.path.join(d, "d'ir", "in"), "w") as f:
    f.write("in\n")
for n in os.listdir(d):
    os.utime(os.path.join(d, n), ns=(1609556645_000000000, 1609556645_000000000), follow_symlinks=False)
os.utime(os.path.join(d, "d'ir", "in"), ns=(1609556645_000000000, 1609556645_000000000))
EOF
cat > "$S/names.py" <<'EOF'
import os, sys
d = sys.argv[1]
j = lambda n: os.path.join(d, n)
os.rename(j("it's"), j("it's moved"))
with open(j("nl\nx"), "a") as f:
    f.write("more\n")
os.unlink(j("gl*b"))
os.rename(j("d'ir"), j("d ir*2"))
with open(j("d ir*2/in"), "a") as f:
    f.write("x\n")
with open(j("new'one\n"), "w") as f:
    f.write("n\n")
os.chmod(j("-dash"), 0o600)
os.rename(j("do$ll"), j("b\\s"))
EOF
scheck "$D" "python3 $S/names.py $D"

# Grouped reads and writes. verify reads 100 paths per stat, sha256sum,
# getfattr and lsattr; a batch puts up to 64 originals back with one
# program per metadata value. Names with a newline, a backslash, a
# leading dash, bytes that are not UTF-8, in a plain directory and in
# directories whose names make the temps' names odd too.
cat > "$S/grp-base.py" <<'EOF'
import os, sys
d = os.fsencode(sys.argv[1])
T = 1609556645_000000000
names = [b"nl\nx", b"b\\s", b"-dash", b"bad\xff", b"sp ace"] + [b"p%02d" % i for i in range(10)]
for sub in [b"", b"d\nnl", b"d\\bs", b"d\xfe"]:
    dd = os.path.join(d, sub) if sub else d
    os.makedirs(dd, exist_ok=True)
    for n in names:
        p = os.path.join(dd, n)
        with open(p, "wb") as f:
            f.write(p + b"\n")
        os.chmod(p, 0o640)
        os.setxattr(p, "user.a", n)
        os.utime(p, ns=(T, T))
    os.mkfifo(os.path.join(dd, b"fi"), 0o600)
    os.utime(os.path.join(dd, b"fi"), ns=(T, T))
for sub in [b"d\nnl", b"d\\bs", b"d\xfe", b""]:
    os.utime(os.path.join(d, sub) if sub else d, ns=(T, T))
EOF
cat > "$S/grp.py" <<'EOF'
import os, sys
d = os.fsencode(sys.argv[1])
for dd, dirs, files in os.walk(d):
    for n in files:
        p = os.path.join(dd, n)
        if n == b"fi":
            os.unlink(p)
            continue
        with open(p, "ab") as f:
            f.write(b"more\n")
        os.chmod(p, 0o600)
        os.setxattr(p, "user.a", b"changed")
        os.setxattr(p, "user.b", b"new")
EOF
grp_base() { rm -rf "$D"; mkdir -p "$D"; python3 "$S/grp-base.py" "$D"; }

echo "--- grouped reads and writes: odd names"
D=$E/grp
grp_base
scheck "$D" "python3 $S/grp.py $D"
# How many paths a complete run verifies (scheck's last run had nothing
# to do).
grp_base
hg -- python3 "$S/grp.py" "$D" || die "session failed"
rbsh "$(basename "$(txdir)")"
VER_ALL=$(sed -n 's/.*; \([0-9]*\) paths verified$/\1/p' "$S/sh.out")
# 60 files and 4 fifos put back, 4 directories' times.
[ "$VER_ALL" = 68 ] || { cat "$S/sh.out"; die "grouped: $VER_ALL paths verified, expected 68"; }

# A file gone between verify's check of a group's paths and the group's
# stat (or sha256sum): the lines after it must not shift onto the wrong
# files. Exactly that file (and its directory's mtime, which the removal
# changed) is reported, everything else verified.
for tool in stat sha256sum; do
    echo "--- grouped reads: a file removed while verify's $tool reads its group"
    grp_base
    hg -- python3 "$S/grp.py" "$D" || die "session failed"
    V=$D/p05
    mkbin "$S/bin-vanish" "$tool"
    cat > "$S/bin-vanish/$tool" <<EOF
#!/bin/sh
# The first $tool over many paths that include $V removes it first.
if [ \$# -gt 5 ] && [ -e "$S/vanish.arm" ]; then
    for a in "\$@"; do
        if [ "\$a" = "$V" ]; then rm -f "$S/vanish.arm" "$V"; break; fi
    done
fi
exec $(command -v "$tool") "\$@"
EOF
    chmod 755 "$S/bin-vanish/$tool"
    touch "$S/vanish.arm"
    BIN=$S/bin-vanish
    rbsh "$(basename "$(txdir)")"
    BIN=$S/bin
    cat "$S/sh.out"
    [ ! -e "$S/vanish.arm" ] || die "$tool: the group read never included $V"
    [ $RC = 4 ] || die "$tool: exit $RC, expected 4 (paths not verified)"
    # Reported: the file, and its directory's mtime (the removal changed
    # it); nothing else.
    sed -n '/^verification found differences:$/,/^rolled back/p' "$S/sh.out" | grep -a '^  ' > "$S/bad"
    [ "$(wc -l < "$S/bad")" = 2 ] || { cat "$S/bad"; die "$tool: $(wc -l < "$S/bad") paths reported, expected $V and its directory"; }
    case $tool in
    stat) grep -aqx "  $V: missing" "$S/bad" || die "stat: $V not reported missing" ;;
    sha256sum) grep -aq "^  $V: " "$S/bad" || die "sha256sum: $V not reported" ;;
    esac
    grep -aqx "  $D: mtime differs from the original" "$S/bad" || die "$tool: its directory's mtime not reported"
    grep -aq "; $((VER_ALL - 2)) paths verified\$" "$S/sh.out" || die "$tool: not every other path verified (expected $((VER_ALL - 2)))"
done

echo "--- a copy in a new directory, the original directory moved back over it"
# The rerun finds the original a.conf where the session's copy was: not a
# copy left by another rollback (the directory is not the session's).
D=$E/cp
rm -rf "$D"
mkdir -p "$D/conf.d"
printf 'a\n' > "$D/conf.d/a.conf"
scheck "$D" "cd $D && mv conf.d conf.d.old && mkdir conf.d && cp -p conf.d.old/a.conf conf.d/"

echo "--- exchange without exch (through a temp name)"
mkbin "$S/bin-noexch" exch
BIN=$S/bin-noexch
D=$E/ops
base_ops
scheck "$D" "$H rename-exchange $D/f $D/g"
base_ops
scheck "$D" "$H rename-exchange $D/f $D/sub"

echo "--- exchange without exch, interrupted between the renames"
# A mv that kills rollback.sh (its parent) during an exchange through the
# temp name: right after the first rename (hop 1), or before the last
# (hop 2). A rerun finds the objects where the killed run left them and
# finishes the exchange.
REALMV=$(command -v mv)
for hop in 1 2; do
    mkbin "$S/bin-xkill" exch mv
    sed -e "s|REALMV|$REALMV|g" -e "s|HOP|$hop|g" > "$S/bin-xkill/mv" <<'EOF'
#!/bin/sh
last=
for a in "$@"; do last=$a; done
case "$*" in
*.hostgraph-rb-xchg-*)
	case $last in
	*.hostgraph-rb-xchg-*)
		REALMV "$@" || exit 1
		[ HOP = 1 ] && kill -KILL $PPID
		exit 0
		;;
	*) [ HOP = 2 ] && { kill -KILL $PPID; exit 1; } ;;
	esac
	;;
esac
exec REALMV "$@"
EOF
    chmod 755 "$S/bin-xkill/mv"
    base_ops
    treefp "$D" --no-mtime . > "$S/xk-before-nm.fp"
    hg -- bash -c "$H rename-exchange $D/f $D/g" || die "session failed"
    TX=$(basename "$(txdir)")
    BIN=$S/bin-xkill
    rbsh "$TX"
    [ $RC = 137 ] || { cat "$S/sh.out"; die "hop $hop: the killed run exited $RC"; }
    ls -A "$D" | grep -q '^\.hostgraph-rb-xchg-' || die "hop $hop: no temp name left"
    BIN=$S/bin-noexch
    rbsh "$TX" --dry-run
    cat "$S/sh.out"
    [ $RC = 0 ] || die "hop $hop: dry run after the interruption: exit $RC"
    grep -q 'CONFLICT' "$S/sh.out" && die "hop $hop: a conflict after the interruption"
    grep -q 'dry run: 1 to do' "$S/sh.out" || die "hop $hop: the exchange is not to do"
    rbsh "$TX"
    cat "$S/sh.out"
    [ $RC = 0 ] || die "hop $hop: rerun after the interruption: exit $RC"
    ls -A "$D" | grep -q '^\.hostgraph-rb-xchg-' && die "hop $hop: temp name left after the rerun"
    # The killed run changed the directory after the session; the rerun
    # keeps its times (no log of its own).
    treefp "$D" --no-mtime . | diff "$S/xk-before-nm.fp" - >&2 \
        || die "hop $hop: tree differs after the rerun"
    rbsh "$TX"
    grep -q 'nothing to do: every step is already done' "$S/sh.out" || { cat "$S/sh.out"; die "hop $hop: third run did something"; }
done
BIN=$S/bin

echo "--- conflicts"
D=$E/c
rm -rf "$D"
mkdir -p "$D"
printf 'one\n' > "$D/f"
printf 'two\n' > "$D/g"
touch -d '2021-01-02 03:04:05' "$D/f" "$D/g"
treefp "$D" > "$S/c-before.fp"
hg -- bash -c "printf x >> $D/f; printf y >> $D/g" || die "session failed"
TX=$(basename "$(txdir)")
printf 'later\n' >> "$D/f"
treefp "$D" > "$S/c-after.fp"
rbsh "$TX" --dry-run
cat "$S/sh.out"
[ $RC = 3 ] || die "dry run with a conflict: exit $RC, expected 3"
grep -q 'restore   .*/c/f  (changed in step 0)  \[CONFLICT: content changed after the session (ctime ' "$S/sh.out" || die "conflict not reported"
rbsh "$TX"
[ $RC = 3 ] || die "run with a conflict: exit $RC, expected 3"
grep -q 'stopped before changing anything: 1 conflict, 1 can be forced' "$S/sh.out" || die "no stop message"
treefp "$D" | diff "$S/c-after.fp" - >&2 || die "a stopped rollback.sh changed something"
rbsh "$TX" --skip-conflicts
cat "$S/sh.out"
[ $RC = 4 ] || die "--skip-conflicts: exit $RC, expected 4"
grep -q '/c/g  (changed in step 0)  \[done\]' "$S/sh.out" || die "g not restored with --skip-conflicts"
grep -q '/c/f  (changed in step 0)  \[SKIPPED: content changed after the session' "$S/sh.out" || die "f not skipped"
[ "$(cat "$D/f")" = "$(printf 'one\nxlater')" ] || die "f changed by --skip-conflicts"
rbsh "$TX" --force
cat "$S/sh.out"
[ $RC = 0 ] || die "--force: exit $RC"
grep -q '/c/f  (changed in step 0)  \[forced: content changed after the session' "$S/sh.out" || die "f not forced"
treefp "$D" | diff "$S/c-before.fp" - >&2 || die "tree differs after --force"

# Already as the rollback wants it (docs/rollback.md -> Conflicts):
# a path written again after the session with the original's
# content and metadata is done, not a conflict, for every kind that puts
# an original back (restore, replace, a move back, recreate): its times
# are left.
# The binary and rollback.sh alike; each run on a fresh session.
echo "--- same content"
D=$E/sc
for who in bin sh; do
    rm -rf "$D"
    mkdir -p "$D"
    printf 'one\n' > "$D/f"
    printf 'two\n' > "$D/g"
    printf 'three\n' > "$D/m"
    printf 'four\n' > "$D/r"
    touch -d '2021-01-02 03:04:05' "$D/f" "$D/g" "$D/m" "$D/r"
    treefp "$D" --no-mtime . --no-mtime f --no-mtime g --no-mtime m --no-mtime r > "$S/sc-before.fp"
    hg -- bash -c "printf x >> $D/f; printf n > $D/g.new; mv $D/g.new $D/g; mv $D/m $D/m2; rm $D/r" || die "session failed"
    TX=$(basename "$(txdir)")
    # After the session: the originals written again (new times), the
    # moved file gone from where the session put it.
    printf 'one\n' > "$D/f"
    rm "$D/g"; printf 'two\n' > "$D/g"
    rm "$D/m2"; printf 'three\n' > "$D/m"
    printf 'four\n' > "$D/r"
    treefp "$D" > "$S/sc-after.fp"
    # The dry run lists every step with its verdict; the run then has
    # nothing to do.
    for run in dry real; do
        args=
        [ $run = dry ] && args=--dry-run
        if [ $who = bin ]; then
            RC=0; rb "$TX" $args > "$S/sh.out" 2>&1 || RC=$?
        else
            rbsh "$TX" $args
        fi
        cat "$S/sh.out"
        [ $RC = 0 ] || die "same content ($who, $run): exit $RC, expected 0"
        grep -q 'CONFLICT\|SKIPPED\|verify:' "$S/sh.out" && die "same content ($who, $run): a conflict or a verify line"
        [ $run = dry ] || continue
        for n in f g m r; do
            grep -q "/sc/$n .*the original's content and metadata are there" "$S/sh.out" || die "same content ($who): $n not done as the original's content"
        done
    done
    grep -q 'nothing to do: every step is already done' "$S/sh.out" || die "same content ($who): the run had something to do"
    treefp "$D" | diff "$S/sc-after.fp" - >&2 || die "same content ($who): the rollback changed something (times included)"
    treefp "$D" --no-mtime . --no-mtime f --no-mtime g --no-mtime m --no-mtime r | diff "$S/sc-before.fp" - >&2 || die "same content ($who): not as before the session"
done

echo "--- pending marker: finishing a rollback the binary did not"
# The binary rolls back with --force and is killed after writing its
# first temp file. The script refuses without --pending; with it, it
# takes --force from the marker, removes the binary's temp, finishes,
# records the end in the rollback's transaction and removes the marker.
# The binary's temp changed the directory (which has no times step: the
# session changed no entries in it); the script puts back the times the
# binary's log recorded before that change (pending_kept).
D=$E/p
rm -rf "$D"
mkdir -p "$D"
printf 'one\n' > "$D/f"
printf 'two\n' > "$D/g"
touch -d '2021-01-02 03:04:05.123456789' "$D"
treefp "$D" > "$S/p-before.fp"
hg -- bash -c "printf x >> $D/f; printf y >> $D/g" || die "session failed"
TX=$(basename "$(txdir)")
printf 'later\n' >> "$D/g"
rc=0; rb "$TX" --force --test-crash-at after-temp-write:0 --test-crash-mode kill > "$S/out" 2>&1 || rc=$?
[ $rc = 137 ] || { cat "$S/out"; die "the binary's crash: exit $rc"; }
RID=$(basename "$(txdir)")
[ "$RID" != "$TX" ] || die "no rollback transaction"
M=/var/lib/hostgraph/pending/$RID
[ -f "$M" ] || die "no pending marker after the crash"
grep -qx 'conflicts=force' "$M" || { cat "$M"; die "marker without conflicts=force"; }
cp "$M" "$S/marker.copy"
ls -A "$D" | grep -q '^\.hostgraph-rb-0-' || die "the crash left no temp file"
rbsh "$TX"
cat "$S/sh.out"
[ $RC = 2 ] || die "rollback.sh ran beside a pending rollback: exit $RC"
grep -q "a rollback of ${TX##*-} by hostgraph did not finish ($M): run 'hostgraph recover'" "$S/sh.out" || die "no pending message"
rbsh "$TX" --pending "$M"
cat "$S/sh.out"
[ $RC = 0 ] || die "--pending: exit $RC"
grep -q 'conflicts: as the interrupted rollback started (--force)' "$S/sh.out" || die "--force not taken from the marker"
grep -q "^removed $D/\.hostgraph-rb-0-.* (left by an interrupted rollback)" "$S/sh.out" || die "the binary's temp not removed"
[ -e "$M" ] && die "--pending left the marker"
ls -A "$D" | grep -q '^\.hostgraph-rb-' && die "temp left after --pending"
treefp "$D" | diff "$S/p-before.fp" - >&2 \
    || die "tree differs after --pending (the directory's times too)"
grep -qx 'status=finished' "$STATE/tx/$RID/completed" || { cat "$STATE/tx/$RID/completed"; die "no completion record"; }
grep -qx 'by=rollback.sh' "$STATE/tx/$RID/completed" || die "completion record: by"
# The end in nanoseconds (GNU date and uutils have %N): what a later
# rollback compares ctimes with.
grep -qx 'end_ns=[0-9]\{19\}' "$STATE/tx/$RID/completed" || { cat "$STATE/tx/$RID/completed"; die "completion record: end_ns"; }
[ -e "$STATE/tx/$TX/completed" ] && die "completion record in the session's transaction"
"$HG_BIN" list --state-dir "$STATE" > "$S/list.out"
grep "${TX##*-}" "$S/list.out" | grep -q 'rolled back' || { cat "$S/list.out"; die "list: the session not shown rolled back"; }
grep "${RID##*-}" "$S/list.out" | grep -q 'finished' || { cat "$S/list.out"; die "list: the rollback not shown finished"; }
"$HG_BIN" show --state-dir "$STATE" "$RID" > "$S/show.out"
grep -q 'rollback, finished by rollback.sh' "$S/show.out" || { head -5 "$S/show.out"; die "show: not finished by rollback.sh"; }
rb "$TX" > "$S/out" || { cat "$S/out"; die "rollback TX after the script: exit $?"; }
grep -q 'nothing to do: every step is already done' "$S/out" || { cat "$S/out"; die "rollback TX after the script did something"; }
# The script's end recorded, its marker removal lost: recover only
# removes the marker.
cp "$S/marker.copy" "$M"
"$HG_BIN" recover > "$S/out" 2>&1 || { cat "$S/out"; die "recover: exit $?"; }
grep -q "rollback ${RID##*-} had finished (finished, by rollback.sh); marker removed" "$S/out" || { cat "$S/out"; die "recover output"; }
[ -e "$M" ] && die "recover left the marker"

echo "--- pending: a copy an earlier step put back (dpkg's status-old)"
# dpkg's database checkpoint, twice: unlink status-old, link status to
# status-old, rename status-new over status. The plan puts the first
# status back at status-old (undoing the second run), then at status,
# then unlinks it from status-old and recreates the first status-old.
# The binary is killed after putting status back. The script keeps no
# log: the copy at status-old is the one the earlier step put there, so
# the unlink removes it (found on hg-u24 by the crash test).
D=$E/d
rm -rf "$D"
mkdir -p "$D"
printf 'db\n' > "$D/status"
printf 'db\n' > "$D/status-old"
touch -d '2021-01-02 03:04:05.5' "$D/status-old"
touch -d '2021-01-02 03:04:06.5' "$D/status"
touch -d '2021-01-02 03:04:05.123456789' "$D"
treefp "$D" > "$S/d-before.fp"
hg -- bash -c "cd $D && for v in 1 2; do rm -f status-old && ln status status-old && printf 'db \$v\n' > status-new && mv status-new status; done" \
    || die "session failed"
TX=$(basename "$(txdir)")
rb "$TX" --dry-run --json > "$S/plan.json" || true
N=$(python3 - "$S/plan.json" "$D" << 'EOF'
import json, sys
p = json.load(open(sys.argv[1]))
d = sys.argv[2]
kinds = [(s["kind"], s["path"][len(d) + 1:]) for s in p["steps"] if s["path"].startswith(d + "/")]
# The shape this section is about (the step numbers vary with the plan).
want = [("unlink", "status-old"), ("recreate", "status-old"), ("replace", "status"),
        ("unlink", "status-old"), ("recreate", "status-old")]
got = [k for k in kinds if k in want]
assert got == want, kinds
print([s["n"] for s in p["steps"] if s["kind"] == "replace" and s["path"] == d + "/status"][0])
EOF
) || die "plan shape"
rc=0; rb "$TX" --test-crash-at "after-rename:$N" --test-crash-mode kill > "$S/out" 2>&1 || rc=$?
[ $rc = 137 ] || { cat "$S/out"; die "the binary's crash: exit $rc"; }
RID=$(basename "$(txdir)")
M=/var/lib/hostgraph/pending/$RID
[ -f "$M" ] || die "no pending marker after the crash"
[ "$(cat "$D/status-old")" = db ] && [ "$(cat "$D/status")" = db ] || die "the binary did not put both copies back before its crash"
rbsh "$TX" --pending "$M"
cat "$S/sh.out"
[ $RC = 0 ] || die "--pending (status-old): exit $RC"
[ -e "$M" ] && die "--pending left the marker"
treefp "$D" | diff "$S/d-before.fp" - >&2 || die "tree differs after --pending (status-old)"
# The binary in the same place, without a record of the interrupted run
# (its transaction and marker removed, as after a rollback.sh run that
# records nothing usable): exec.zig takes the copy the same way.
rm -rf "$D"
mkdir -p "$D"
printf 'db\n' > "$D/status"
printf 'db\n' > "$D/status-old"
touch -d '2021-01-02 03:04:05.5' "$D/status-old"
touch -d '2021-01-02 03:04:06.5' "$D/status"
touch -d '2021-01-02 03:04:05.123456789' "$D"
treefp "$D" --no-mtime . > "$S/d-before-nm.fp"
hg -- bash -c "cd $D && for v in 1 2; do rm -f status-old && ln status status-old && printf 'db \$v\n' > status-new && mv status-new status; done" \
    || die "session failed (binary variant)"
TX=$(basename "$(txdir)")
rc=0; rb "$TX" --test-crash-at "after-rename:$N" --test-crash-mode kill > "$S/out" 2>&1 || rc=$?
[ $rc = 137 ] || { cat "$S/out"; die "the binary's crash (binary variant): exit $rc"; }
RID=$(basename "$(txdir)")
rm -f "/var/lib/hostgraph/pending/$RID"
rm -rf "${STATE:?}/tx/$RID"
rc=0; rb "$TX" -v > "$S/out" 2>&1 || rc=$?
cat "$S/out"
[ $rc = 0 ] || die "the binary after the interrupted run: exit $rc"
grep -q "status-old  (link added in the session)  \\[done\\]" "$S/out" || die "the binary did not remove the interrupted run's copy"
# The directory's times: decided again (the interrupted run's dir_times
# went with its transaction), so kept.
treefp "$D" --no-mtime . | diff "$S/d-before-nm.fp" - >&2 || die "tree differs after the binary (status-old)"

echo "--- pending: directory times as the binary decided them"
# The binary is killed after it removed the session's file: the directory's
# mtime is now the rollback's own. Its dir_times (decided before its first
# action) still restores the directory's times; without that file the
# script decides again and keeps them.
for variant in file missing; do
    D=$E/t
    rm -rf "$D"
    mkdir -p "$D"
    printf 'one\n' > "$D/f"
    touch -d '2021-01-02 03:04:05.123456789' "$D"
    treefp "$D" > "$S/t-before.fp"
    treefp "$D" --no-mtime . > "$S/t-before-nm.fp"
    hg -- bash -c "printf n > $D/new" || die "session failed"
    TX=$(basename "$(txdir)")
    rc=0; rb "$TX" --test-crash-at before-rb-done:0 --test-crash-mode kill > "$S/out" 2>&1 || rc=$?
    [ $rc = 137 ] || { cat "$S/out"; die "the binary's crash: exit $rc"; }
    RID=$(basename "$(txdir)")
    M=/var/lib/hostgraph/pending/$RID
    [ -f "$M" ] || die "no pending marker after the crash"
    [ ! -e "$D/new" ] || die "the binary did not remove new before its crash"
    DT=$STATE/tx/$RID/dir_times
    grep -qx 'v=1' "$DT" && grep -qx 'steps=2' "$DT" && grep -qx 'times=1' "$DT" && grep -qx 'run=1' "$DT" \
        || { cat "$DT"; die "dir_times"; }
    [ $variant = file ] || rm -f "$DT"
    rbsh "$TX" --pending "$M"
    cat "$S/sh.out"
    [ $RC = 0 ] || die "--pending ($variant): exit $RC"
    [ -e "$M" ] && die "--pending left the marker"
    if [ $variant = file ]; then
        grep -q "directory times: as the interrupted rollback decided ($DT)" "$S/sh.out" || die "dir_times not used"
        treefp "$D" | diff "$S/t-before.fp" - >&2 || die "directory times not restored from dir_times"
    else
        grep -q "directory times: $DT is missing; decided again now" "$S/sh.out" || die "missing dir_times not reported"
        treefp "$D" | diff "$S/t-before.fp" - > /dev/null && die "directory times restored without dir_times"
        treefp "$D" --no-mtime . | diff "$S/t-before-nm.fp" - >&2 || die "tree differs after --pending ($variant)"
    fi
done
# dir_times for another plan is not used.
D=$E/t
rm -rf "$D"
mkdir -p "$D"
hg -- bash -c "printf n > $D/new" || die "session failed"
TX=$(basename "$(txdir)")
rc=0; rb "$TX" --test-crash-at before-rb-done:0 --test-crash-mode kill > "$S/out" 2>&1 || rc=$?
[ $rc = 137 ] || { cat "$S/out"; die "the binary's crash: exit $rc"; }
RID=$(basename "$(txdir)")
printf 'v=1\nsteps=7\ntimes=1\nrun=1\n' > "$STATE/tx/$RID/dir_times"
rbsh "$TX" --pending "/var/lib/hostgraph/pending/$RID"
[ $RC = 0 ] || { cat "$S/sh.out"; die "--pending (other plan): exit $RC"; }
grep -q "directory times: .*/dir_times is for another plan; decided again now" "$S/sh.out" || { cat "$S/sh.out"; die "other plan's dir_times not refused"; }

echo "--- a large plan: the script's work grows linearly with it"
# The check pass (--dry-run) of a plan 10 times larger takes about 10
# times longer; a scan of the whole plan per step would make it about 100
# (rollback.sh took 32 minutes at boot for 3373 steps that way). Files
# beneath directories the session renamed: their checks resolve through
# the renames (RL_N).
lin() {
    D=$E/lin$1
    rm -rf "$D"
    mkdir -p "$D"
    python3 - "$D" "$1" <<'EOF'
import os, sys
d, n = sys.argv[1], int(sys.argv[2])
for i in range(n):
    sub = os.path.join(d, "a%02d" % (i % 20), "b%d" % (i % 3))
    os.makedirs(sub, exist_ok=True)
    with open(os.path.join(sub, "f%05d" % i), "w") as fh:
        fh.write("x\n")
EOF
    hg -- bash -c "find $D -type f -exec sh -c 'for f; do echo y >> \"\$f\"; done' sh {} +; for k in 00 01 02; do mv $D/a\$k $D/a\$k.old; done" ||
        die "session ($1 files) failed"
    LTX=$(basename "$(txdir)")
    t0=$(date +%s%N)
    rbsh "$LTX" --dry-run
    t1=$(date +%s%N)
    [ $RC = 0 ] || { tail -n 5 "$S/sh.out"; die "dry run ($1 files): exit $RC"; }
    grep -q '^dry run: [0-9]* to do, 0 already done, 0 conflicts; nothing changed' "$S/sh.out" || { tail -n 3 "$S/sh.out"; die "dry run ($1 files): not all to do"; }
    LMS=$(((t1 - t0) / 1000000))
    echo "  $1 files: $(grep -c '^  ' "$S/sh.out") steps listed, ${LMS} ms"
}
lin 100
small=$LMS
lin 1000
large=$LMS
[ "$small" -gt 0 ] || small=1
ratio=$((large / small))
echo "  ratio $ratio (linear about 10)"
[ "$ratio" -lt 30 ] || die "rollback.sh --dry-run grows faster than the plan: ${small} ms for 100 files, ${large} ms for 1000"
rm -rf "$E/lin100" "$E/lin1000"

echo "--- objects another transaction's rollback put back"
# A creates new and nd, modifies f and moves g to h; B removes all four
# names; the binary rolls B back (copies: new inodes). A's rollback.sh
# cannot read B's rollback: every one is a conflict, never skipped. The
# binary does not follow them either (see below).
D=$E/o
rm -rf "$D"
mkdir -p "$D"
printf 'one\n' > "$D/f"
printf 'two\n' > "$D/g"
hg -- bash -c "printf n > $D/new; mkdir $D/nd; printf x >> $D/f; mv $D/g $D/h" || die "session A failed"
TXA=$(basename "$(txdir)")
treefp "$D" --no-mtime . > "$S/o-a-nm.fp"
hg -- bash -c "rm $D/new $D/f $D/h; rmdir $D/nd" || die "session B failed"
TXB=$(basename "$(txdir)")
rb "$TXB" > "$S/out" || { cat "$S/out"; die "rollback of B failed"; }
treefp "$D" --no-mtime . | diff "$S/o-a-nm.fp" - >&2 || die "rollback of B: not A's end state"
treefp "$D" > "$S/o-ab.fp"
rbsh "$TXA"
cat "$S/sh.out"
[ $RC = 3 ] || die "rollback.sh of A after B's rollback: exit $RC, expected 3"
for n in new nd f h; do
    grep -q "$D/$n .*\[CONFLICT" "$S/sh.out" || die "$n: not a conflict"
done
treefp "$D" | diff "$S/o-ab.fp" - >&2 || die "rollback.sh changed something despite conflicts"
# The binary follows copies that replaced an object, not ones recreated
# after their name was gone: the same four conflicts.
rc=0; rb "$TXA" > "$S/out" || rc=$?
cat "$S/out"
[ $rc = 3 ] || die "the binary's rollback of A after B's rollback: exit $rc, expected 3"
for n in new nd f h; do
    grep -q "$D/$n .*\[CONFLICT" "$S/out" || die "binary: $n not a conflict"
done
grep -q "changed by later transaction ${TXB##*-}, rolled back since" "$S/out" || die "binary: B's rollback not named"
treefp "$D" | diff "$S/o-ab.fp" - >&2 || die "the binary changed something despite conflicts"
rbsh "$TXA" --force
cat "$S/sh.out"
[ $RC = 4 ] || die "rollback.sh --force of A: exit $RC, expected 4 (the move cannot be forced)"
[ -e "$D/new" ] || [ -e "$D/nd" ] && die "--force left the copies of new, nd"
[ "$(cat "$D/f")" = one ] || die "--force did not restore f"
[ -e "$D/h" ] && [ ! -e "$D/g" ] || die "--force moved h, which cannot be forced"

echo "--- another time zone than the session's"
# %y prints local time: the script runs with TZ=UTC0 whatever it inherits,
# so a run from another zone (the boot unit, a DST change) compares the
# same strings: the directory's times come back to the nanosecond.
D=$E/tz
rm -rf "$D"
mkdir -p "$D/sub"
printf 'f\n' > "$D/sub/f"
printf 'x\n' > "$D/sub/x"
touch -d '2021-01-02 03:04:05.123456789' "$D/sub/f" "$D/sub/x" "$D/sub"
treefp "$D" > "$S/tz-before.fp"
TZ=America/New_York hg -- bash -c "rm $D/sub/x; printf more >> $D/sub/f" || die "session failed"
TX=$(basename "$(txdir)")
RBENV="TZ=Pacific/Chatham LANG=de_DE.UTF-8 LC_TIME=de_DE.UTF-8"
rbsh "$TX"
RBENV=
cat "$S/sh.out"
[ $RC = 0 ] || die "rollback.sh in another time zone: exit $RC"
grep -q 'nanoseconds' "$S/sh.out" && die "nanosecond test failed in another time zone"
grep -q "times     $D/sub  (changed in step [0-9]*)  \[done\]" "$S/sh.out" || die "directory times not put back in another time zone"
treefp "$D" | diff "$S/tz-before.fp" - >&2 || die "tree differs after rollback.sh in another time zone"

echo "--- no getfattr, setfattr, lsattr, chattr"
mkbin "$S/bin-notools" getfattr setfattr lsattr chattr
BIN=$S/bin-notools
D=$E/ops
base_ops
hg -- bash -c "printf more >> $D/f" || die "session failed"
TX=$(basename "$(txdir)")
rbsh "$TX"
cat "$S/sh.out"
[ $RC = 4 ] || die "without xattr tools: exit $RC, expected 4"
grep -q 'note: no getfattr/setfattr: extended attributes' "$S/sh.out" || die "missing tools not said"
grep -q "  $D/f  (extended attributes: no setfattr)" "$S/sh.out" || die "lost xattrs not listed"
[ "$(cat "$D/f")" = one ] || die "content not restored without xattr tools"
base_ops
hg -- bash -c "chattr +i $D/f" || die "session failed"
TX=$(basename "$(txdir)")
rbsh "$TX"
cat "$S/sh.out"
[ $RC = 3 ] || die "immutable without chattr: exit $RC, expected 3"
grep -q 'CONFLICT, cannot be forced: immutable or append-only: needs chattr to clear it' "$S/sh.out" || die "no chattr conflict"
chattr -i "$D/f"
BIN=$S/bin

echo "--- forced over a file made immutable after the session: cleared first"
# The original goes back through a temp renamed over the file (a batch:
# its immutable flag is read and cleared with the batch's other targets).
base_ops
hg -- bash -c "printf more >> $D/f; printf more >> $D/g" || die "session failed"
TX=$(basename "$(txdir)")
chattr +i "$D/f"
rbsh "$TX" --force
cat "$S/sh.out"
[ $RC = 0 ] || { chattr -i "$D/f"; die "forced over an immutable file: exit $RC, expected 0"; }
grep -q "$D/f .*\[forced: .*immutable/append-only cleared\]" "$S/sh.out" || die "clearing not said"
[ "$(cat "$D/f")" = one ] || die "content not restored over an immutable file"
lsattr -d "$D/f" | awk '{ exit ($1 ~ /i/) }' || die "the restored file is immutable"

echo "--- a stat without nanoseconds"
mkbin "$S/bin-coarse" stat
cat > "$S/bin-coarse/stat" <<'EOF'
#!/bin/sh
# Like a stat that keeps only 100 ns: the last two digits of every
# fraction are zero.
/usr/bin/stat "$@" | sed 's/\.\([0-9]\{7\}\)[0-9][0-9]\([ |]\)/.\100\2/g'
EOF
chmod 755 "$S/bin-coarse/stat"
BIN=$S/bin-coarse
D=$E/coarse
rm -rf "$D"
mkdir -p "$D/sub"
printf 'f\n' > "$D/sub/f"
printf 'g\n' > "$D/sub/g"
touch -d '2021-01-02 03:04:05.123456789' "$D/sub/f" "$D/sub/g" "$D/sub"
treefp "$D" > "$S/coarse-before.fp"
hg -- bash -c "rm $D/sub/g; printf x >> $D/sub/f" || die "session failed"
TX=$(basename "$(txdir)")
rbsh "$TX"
cat "$S/sh.out"
[ $RC = 0 ] || die "coarse stat: exit $RC"
grep -q 'note: this stat does not print nanoseconds: directory times are left alone' "$S/sh.out" || die "coarse stat not said"
grep -q "times     $D/sub  (changed in step [0-9]*)  \[already done: left alone: this stat does not print nanoseconds\]" "$S/sh.out" || die "directory times not left alone"
treefp "$D" --no-mtime sub | diff <(grep -v '^sub ' "$S/coarse-before.fp") <(grep -v '^sub ' -) >&2 || die "tree differs (besides sub's mtime) with a coarse stat"
BIN=$S/bin

echo "--- crashed session: rollback --script"
D=$E/crash
rm -rf "$D"
mkdir -p "$D/d"
printf 'f\n' > "$D/f"
printf 'g\n' > "$D/g"
printf 'b\n' > "$D/d/b"
touch -d '2021-01-02 03:04:05' "$D/f" "$D/g" "$D/d/b"
treefp "$D" > "$S/crash-before.fp"
"$HG_BIN" trace --state-dir "$STATE" -- bash -c "printf x >> $D/f; rm $D/g; mv $D/d $D/d2; printf y >> $D/d2/b; printf n > $D/new; touch $S/ready; sleep 0.1; exec sleep 60" > "$S/sess.out" 2>&1 &
sup=$!
for _ in $(seq 100); do [ -f "$S/ready" ] && break; sleep 0.1; done
[ -f "$S/ready" ] || die "session did not get going: $(cat "$S/sess.out")"
sleep 0.2
kill -KILL "$sup"
wait "$sup" || true
cg=/sys/fs/cgroup/hostgraph/$(basename "$(txdir)")
echo 1 > "$cg/cgroup.kill"
for _ in $(seq 50); do [ "$(sed -n 's/populated //p' "$cg/cgroup.events")" = 0 ] && break; sleep 0.1; done
rmdir "$cg"
TX=$(basename "$(txdir)")
[ -e "$STATE/tx/$TX/rollback.sh" ] && die "a crashed session has a rollback.sh"
"$HG_BIN" rollback --state-dir "$STATE" "$TX" --script > "$S/out" || die "rollback --script failed"
grep -q "^wrote $STATE/tx/$TX/rollback.sh" "$S/out" || die "--script did not say what it wrote"
rbsh "$TX"
cat "$S/sh.out"
[ $RC = 0 ] || die "rollback.sh of a crashed session: exit $RC"
treefp "$D" | diff "$S/crash-before.fp" - >&2 || die "tree differs after the rollback.sh of a crashed session"

echo "all rollback.sh cases done"
