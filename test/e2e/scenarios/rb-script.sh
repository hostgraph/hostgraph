# rollback.sh (phase 2, step 5; invariant 4): every rb-ops and rb-dirrename
# case rolled back by the transaction's generated script instead of the
# binary, with hostgraph out of PATH; the tree must be as before, which is
# what the binary leaves (rb-ops, rb-dirrename). Each script passes `dash
# -n`, runs under dash (rb-ops) or bash (rb-dirrename), and runs a second
# time, changing nothing. Then: names with quotes, spaces, a newline and
# glob characters; the exchange without `exch`; a crashed session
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
    local tx=$1
    shift
    RC=0
    # shellcheck disable=SC2086
    env -i PATH="$BIN" $RBENV "$SH" "$STATE/tx/$tx/rollback.sh" "$@" > "$S/sh.out" 2>&1 || RC=$?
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

echo "--- pending marker: finishing a rollback the binary did not"
# The binary rolls back with --force and is killed after writing its
# first temp file. The script refuses without --pending; with it, it
# takes --force from the marker, removes the binary's temp, finishes,
# records the end in the rollback's transaction and removes the marker.
D=$E/p
rm -rf "$D"
mkdir -p "$D"
printf 'one\n' > "$D/f"
printf 'two\n' > "$D/g"
treefp "$D" --no-mtime . > "$S/p-before-nm.fp"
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
# The binary's run changed the directory before the script took over.
treefp "$D" --no-mtime . | diff "$S/p-before-nm.fp" - >&2 \
    || die "tree differs after --pending"
grep -qx 'status=finished' "$STATE/tx/$RID/completed" || { cat "$STATE/tx/$RID/completed"; die "no completion record"; }
grep -qx 'by=rollback.sh' "$STATE/tx/$RID/completed" || die "completion record: by"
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
