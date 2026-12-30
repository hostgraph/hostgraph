# Another version of hostgraph replaces /var/lib/hostgraph/bin/hostgraph, which the watcher
# runs from, while a `try` is armed: the watcher's rollback still runs, at the deadline and at
# the first attempt, and nothing says that a person is needed. The newer copy stays, and so do
# the boot units (they keep the binary that installed them as the copy's fallback).
# timeout: 180
source "$E2E/lib.sh"
setup try-copy-replaced
[ "$(cat /proc/1/comm)" = systemd ] || skip "try needs systemd as PID 1"
source "$E2E/trynet.sh"
COPY=/var/lib/hostgraph/bin/hostgraph
UNITS="/etc/systemd/system/hostgraph-recover.service /etc/systemd/system/hostgraph-recover-late.service"
CLEANUP_HOOK='tn_disarm; "$HG_BIN" recover --install-unit > /dev/null 2>&1 || true'
F=$E/f
"$HG_BIN" recover --install-unit > /dev/null 2>&1 || die "recover --install-unit"
sha256sum $UNITS > "$S/units"
# A newer version: this binary with its version string changed in place.
python3 - "$HG_BIN" "$S/newer" <<'PY' || die "no version string in the binary"
import re, sys
b = open(sys.argv[1], 'rb').read()
n, k = re.subn(rb'hostgraph \d(\.[0-9A-Za-z.+-]+ \(x86_64-linux, zig )', rb'hostgraph 9\1', b)
open(sys.argv[2], 'wb').write(n)
sys.exit(k == 0)
PY
chmod 755 "$S/newer"

echo orig > "$F"
"$HG_BIN" try --checks none --state-dir "$STATE" --test-confirm-ms 8000 -- sh -c "echo new > $F" > "$S/out" 2>&1 || { cat "$S/out"; die "try failed"; }
TX=$(tn_newtx)
tn_wait 10 "no clock" grep -q '"type":"clock"' "$STATE/tx/$TX/try.jsonl"
cp "$S/newer" "$COPY.new"; mv "$COPY.new" "$COPY"
P=$(systemctl show -p MainPID --value "$(tn_unit "$TX")")
case $(readlink "/proc/$P/exe") in "$COPY (deleted)") ;; *) die "the watcher runs $(readlink "/proc/$P/exe")" ;; esac
[ "$(cat "$F")" = new ] || die "rolled back before the copy was replaced"

tn_wait 60 "not rolled back" grep -q '"type":"rolled_back"' "$STATE/tx/$TX/try.jsonl"
[ "$(cat "$F")" = orig ] || die "f is $(cat "$F")"
tn_journal "$TX" > "$S/journal"
! grep -q 'a person is needed' "$S/journal" || { cat "$S/journal"; die "it says that a person is needed"; }
! grep -q needs_person "$STATE/tx/$TX/try.jsonl" || die "needs_person in try.jsonl"
[ "$(tn_rec "$TX" watcher)" = 1 ] || die "the watcher was restarted"
python3 - "$STATE/tx/$TX/try.jsonl" <<'PY' || die "the rollback came late"
import json, sys
from datetime import datetime
r = {x["type"]: datetime.fromisoformat(x["ts"]) for x in map(json.loads, open(sys.argv[1]))}
late = (r["rolled_back"] - r["clock"]).total_seconds() - 8
print(f"rolled back {late:.1f} s after the deadline")
sys.exit(not -0.5 < late < 5)
PY
cmp -s "$COPY" "$S/newer" || die "the newer copy was replaced"
sha256sum -c --quiet "$S/units" || die "the boot units were rewritten: $(grep ExecStart ${UNITS%% *})"
echo "copy replaced while armed: rolled back at the deadline by the version that armed it"
