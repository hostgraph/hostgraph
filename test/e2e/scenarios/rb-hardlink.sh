# Hard links (test/e2e/cases/rb-hardlink.sh): an inode written in place
# keeps its names; an original put back where the original inode is
# still under another name in the same directory, unchanged, is a hard
# link of it; else a hard link of a name an earlier step of the same
# file put back (any directory), so the names are one inode again; a
# name the log never mentions is one file with the others again too, by the
# file's handle; if somebody removed it after the session, the file is listed
# (report, meta.json `links`, show). rb-script runs the same cases through
# rollback.sh.
source "$E2E/lib.sh"
setup rb-hardlink
D=$E/t
case_() {
    base
    echo "--- $1"
    rbcheck "$D" "$1"
    [ -z "${2:-}" ] || linked "$D" $2
}
LINKS_OUT=$S/rb.out BY_HANDLE=1
source "$E2E/cases/rb-hardlink.sh"
# A put by link is logged as one (a resume removes a leftover link).
base
hg -- bash -c "sed -i s/orig/new/ $D/a" || die "session failed"
TX=$(basename "$(txdir)")
rb "$TX" > "$S/o" || { cat "$S/o"; die "rollback exit"; }
R=$(basename "$(txdir)")
grep '"op":"link"' "$STATE/tx/$R/events.jsonl" | grep '"path":"'"$D"'/.hostgraph-rb-' | grep -qv '"target"' || { cat "$STATE/tx/$R/events.jsonl"; die "no link event"; }
# The name the log never mentions, removed by somebody after the session: in the
# report, in meta.json `links` and in show.
base
hg -- bash -c "sed -i s/other/x/ $D/sub/o" || die "session failed"
rm "$D/o2"
TX=$(basename "$(txdir)")
rb "$TX" > "$S/o" || { cat "$S/o"; die "rollback exit"; }
grep -qxF "  $D/sub/o: 2 names before the session, 1 now; 1 name the log never mentions: not linked, not proven" "$S/o" ||
    { cat "$S/o"; die "the name the log never mentions is not listed"; }
R=$(basename "$(txdir)")
python3 - "$STATE/tx/$R/meta.json" "$D" << 'PY' || die "meta.json links"
import json, sys
m = json.load(open(sys.argv[1])); d = sys.argv[2]
[l] = m['links']
assert l == {'names': [d + '/sub/o'], 'separate': [], 'nlink_before': 2, 'nlink_now': 1}, l
PY
"$HG_BIN" show --state-dir "$STATE" "$R" > "$S/show.out"
grep -q "^links    .*, 1 now (content and metadata back)" "$S/show.out" || { cat "$S/show.out"; die "show: no links line"; }
# Every name replaced: the second and third names are links of the
# first one the rollback put back; their `link` events name it and their
# `identity` is its new inode. A rollback of that rollback finds nothing
# changed (exit 0) and puts the session's three files back.
base
treefp "$D" > "$S/base.fp"
hg -- bash -c "sed -i s/orig/x/ $D/a $D/b $D/.c" || die "session failed"
treefp "$D" > "$S/sess.fp"
TX=$(basename "$(txdir)")
rb "$TX" > "$S/o" || { cat "$S/o"; die "rollback exit"; }
R=$(basename "$(txdir)")
linked "$D" a b .c
python3 - "$STATE/tx/$R/events.jsonl" "$D" "$(stat -c %i "$D/a")" << 'PY' || die "sibling link events"
import json, sys
evs = [json.loads(l) for l in open(sys.argv[1])]
d, ino = sys.argv[2], int(sys.argv[3])
links = [e for e in evs if e['op'] == 'link' and e['path'].startswith(d + '/.hostgraph-rb-')]
assert len(links) == 2, links
creates = {e['seq'] for e in evs if e['op'] in ('create', 'link')}
for l in links:
    assert l['target'] in (d + '/a', d + '/b', d + '/.c'), l
    [idn] = [e for e in evs if e['op'] == 'identity' and e.get('of') == l['seq']]
    assert idn['id']['ino'] == ino, (idn, ino)
PY
rc=0; rb "$R" > "$S/o2" 2>&1 || rc=$?
[ $rc = 0 ] || { cat "$S/o2"; die "rollback of the rollback: exit $rc"; }
treefp "$D" | diff "$S/sess.fp" - >&2 || { cat "$S/o2"; die "the rollback of the rollback did not give the session's tree"; }
# Killed at each step, resumed by recover: the names one inode again.
for fp in after-wal after-temp-write after-rename; do
    hits=0 n=0
    while [ $n -lt 6 ]; do
        base
        hg -- bash -c "sed -i s/orig/x/ $D/a $D/b $D/.c" || die "session failed"
        TX=$(basename "$(txdir)")
        rc=0; rb "$TX" --test-crash-at "$fp:$n" > "$S/o" 2>&1 || rc=$?
        if [ $rc = 137 ]; then
            hits=$((hits + 1))
            rc=0; "$HG_BIN" recover > "$S/o" 2>&1 || rc=$?
            [ $rc = 0 ] || { cat "$S/o"; die "recover after $fp:$n: exit $rc"; }
        else
            [ $rc = 0 ] || { cat "$S/o"; die "$fp:$n: exit $rc"; }
        fi
        treefp "$D" | diff "$S/base.fp" - >&2 || { cat "$S/o"; die "tree differs after $fp:$n"; }
        linked "$D" a b .c
        ! grep -q "^names of one file" "$S/o" || { cat "$S/o"; die "$fp:$n: listed"; }
        n=$((n + 1))
    done
    echo "$fp: $hits crash points"
    [ $hits -ge 3 ] || die "$fp: only $hits crash points hit"
done
echo "rb-hardlink ok"
