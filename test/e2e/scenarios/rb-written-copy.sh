# The session deletes application data (t1) and touches a file of that name elsewhere, which
# was there before it. That file may be the only copy of the data only if the session wrote
# to it: after a chmod alone it goes back like any other, whether the session ended or its
# supervisor was killed (then its end is not known). Written to, it stays.
source "$E2E/lib.sh"
setup rb-written-copy
AD=/var/lib/postgresql/$NAME
CLEANUP_HOOK='rm -rf $AD; rmdir /var/lib/postgresql 2> /dev/null; true'
M=$S/m
bad() { echo "BAD: $*"; tail -n 5 "$S/out" | cut -c1-250; touch "$S/bad"; }
for how in ends killed; do
    k=; [ $how = ends ] || k='; sleep 0.5; kill -9 $PPID; sleep 0.5'
    for do in "chmod 600 $M/t1" "echo x > $M/t1" "cat $AD/t1 > $M/t1"; do
        rm -rf "$M"; mkdir -p "$AD" "$M"; echo rows > "$AD/t1"; seq 100 > "$M/t1"; chmod 640 "$M/t1"
        treefp "$M" > "$S/before"
        # (Killed, its last event is its end: the change well before it.)
        hg -- bash -c "$do; sleep 0.3; rm $AD/t1 $k" > "$S/o" 2>&1 || true
        sleep 0.5; TX=$(hg_newtx); treefp "$M" > "$S/left"
        rc=0; rb "$TX" > "$S/out" 2>&1 || rc=$?
        case $do in
        chmod*) want=0 as=before ;;
        *) want=3 as=left; grep -q "$M/t1 .*application data that has no copy" "$S/out" || bad "$how, $do: the message" ;;
        esac
        [ $rc = $want ] || bad "$how, $do: exit $rc, want $want"
        treefp "$M" | cmp -s - "$S/$as" || bad "$how, $do: $M is not as $as"
    done
done
[ ! -e "$S/bad" ] || die "see the BAD lines"
echo "a file from before the session is a possible copy only if the session wrote to it"
