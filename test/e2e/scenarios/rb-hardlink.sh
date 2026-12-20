# Hard links (test/e2e/cases/rb-hardlink.sh): an inode written in place
# keeps its names; an original put back where the original inode is
# still under another name in the same directory, unchanged, is a hard
# link of it; else a hard link of a name an earlier step of the same
# file put back (any directory), so the names are one inode again; a
# name the log never mentions stays apart, listed as not proven (report,
# meta.json `links`, show). rb-script runs the same cases through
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
LINKS_OUT=$S/rb.out
source "$E2E/cases/rb-hardlink.sh"
# A put by link is logged as one (a resume removes a leftover link).
base
hg -- bash -c "sed -i s/orig/new/ $D/a" || die "session failed"
TX=$(basename "$(txdir)")
rb "$TX" > "$S/o" || { cat "$S/o"; die "rollback exit"; }
R=$(basename "$(txdir)")
grep '"op":"link"' "$STATE/tx/$R/events.jsonl" | grep '"path":"'"$D"'/.hostgraph-rb-' | grep -q '"target":"'"$D"'/' || { cat "$STATE/tx/$R/events.jsonl"; die "no link event"; }
# The name the log never mentions: in meta.json `links` and in show.
base
hg -- bash -c "sed -i s/other/x/ $D/sub/o" || die "session failed"
TX=$(basename "$(txdir)")
rb "$TX" > "$S/o" || { cat "$S/o"; die "rollback exit"; }
R=$(basename "$(txdir)")
python3 - "$STATE/tx/$R/meta.json" "$D" << 'PY' || die "meta.json links"
import json, sys
m = json.load(open(sys.argv[1])); d = sys.argv[2]
[l] = m['links']
assert l == {'names': [d + '/sub/o'], 'separate': [], 'nlink_before': 2, 'nlink_now': 1}, l
PY
"$HG_BIN" show --state-dir "$STATE" "$R" > "$S/show.out"
grep -q "^links    .*, 1 now (content and metadata back)" "$S/show.out" || { cat "$S/show.out"; die "show: no links line"; }
echo "rb-hardlink ok"
