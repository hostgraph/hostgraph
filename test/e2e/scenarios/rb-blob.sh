# A corrupted or missing undo blob: that step is skipped and reported (exit
# 4), the other steps run, and no wrong content is ever written. A file
# with other hardlinks (restored in place) is verified before it is
# truncated.
source "$E2E/lib.sh"
setup rb-blob
D=$E/t
base() {
    rm -rf "$D"
    mkdir -p "$D"
    printf 'f0\n' > "$D/f"
    printf 'g0\n' > "$D/g"
    printf 'h0\n' > "$D/h"
    ln "$D/h" "$D/h2"
}
blob() { # path -> undo blob of its original in the newest transaction
    python3 - "$(txdir)" "$1" <<'PY'
import os, sys
sys.path.insert(0, os.environ["E2E"])
from hgcheck import Tx
tx = Tx(sys.argv[1])
e = [e for e in tx.events if e.get("path") == sys.argv[2] and e.get("before")][0]
print(tx.blob_path(e["before"]["sha256"]))
PY
}
base
hg -- bash -c "printf f1 >> $D/f; printf g1 >> $D/g; printf h1 >> $D/h"
TX=$(basename "$(txdir)")
BF=$(blob "$D/f")
BH=$(blob "$D/h")
printf 'garbage' >> "$BF"
rm "$BH"
rc=0; rb "$TX" > "$S/out" || rc=$?
cat "$S/out"
[ $rc = 4 ] || die "expected exit 4, got $rc"
grep -q "/f  .*SKIPPED: saved original is corrupted" "$S/out" || die "corrupted blob not reported"
grep -q "/h  .*SKIPPED: saved original is missing" "$S/out" || die "missing blob not reported"
[ "$(cat "$D/f")" = "$(printf 'f0\nf1')" ] || die "f was written from a corrupted blob"
[ "$(cat "$D/h")" = "$(printf 'h0\nh1')" ] || die "h was changed without its blob"
[ "$(cat "$D/g")" = g0 ] || die "g was not restored"
ls "$D" | grep -q hostgraph-rb && die "temp file left behind"
true
