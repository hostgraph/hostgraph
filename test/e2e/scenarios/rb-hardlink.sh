# Hard links (test/e2e/cases/rb-hardlink.sh): an inode written in place
# keeps its names; an original put back where the original inode is
# still under another name in the same directory, unchanged, is a hard
# link of it, so the names are one inode again; otherwise a copy with
# the right content (known limit). rb-script runs the same cases through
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
source "$E2E/cases/rb-hardlink.sh"
# A put by link is logged as one (a resume removes a leftover link).
base
hg -- bash -c "sed -i s/orig/new/ $D/a" || die "session failed"
TX=$(basename "$(txdir)")
rb "$TX" > "$S/o" || { cat "$S/o"; die "rollback exit"; }
R=$(basename "$(txdir)")
grep '"op":"link"' "$STATE/tx/$R/events.jsonl" | grep '"path":"'"$D"'/.hostgraph-rb-' | grep -q '"target":"'"$D"'/' || { cat "$STATE/tx/$R/events.jsonl"; die "no link event"; }
echo "rb-hardlink ok"
