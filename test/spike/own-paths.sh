#!/usr/bin/env bash
# Spike 1d (phase 3, step 1): Hostgraph's own fixed paths. On a test
# machine, as root (test/spike/run.sh starts it).
#
# A session under --state-dir /var/tmp/hg-spike/1d writes beneath
# /var/lib/hostgraph/{pending,armed,bin} (the fixed paths of today's
# pending markers and of phase 3's armed markers and binary copy), then
# `show` and `rollback --dry-run` show what Hostgraph makes of them:
# recorded? copied? restored? A second session with the default state dir
# tries the same writes (the state-dir guard). Nothing at those paths is
# read by today's binary except pending/, whose test entry is not a txid
# and is removed at exit; no reboot happens in between.
set -u
BIN=${BIN:-/root/hostgraph/zig-out/bin/hostgraph}
SD=/var/tmp/hg-spike/1d
V=/var/lib/hostgraph
say() { printf '%s %s\n' "$(date -u +%H:%M:%S)" "$*"; }
[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 1; }
created=""
cleanup() {
    rm -f $V/pending/spike1d-not-a-txid
    rm -rf $V/armed-spike1d $V/bin-spike1d
    [ -n "$created" ] && rmdir $V/pending 2>/dev/null
    rm -rf "$SD"
}
trap cleanup EXIT
cleanup
mkdir -p "$SD"
[ -d $V/pending ] || { mkdir -p $V/pending; created=1; }
# armed/ and bin/ do not exist yet in today's layout; the spike uses
# armed-spike1d/ and bin-spike1d/ so that a later phase 3 binary never
# finds a leftover. A pre-session file shows whether originals are copied.
mkdir -p $V/armed-spike1d && echo "before the session" > $V/armed-spike1d/pre
say "== $(uname -r), $($BIN --version)"
say "== session with --state-dir $SD"
$BIN trace --state-dir "$SD" -- sh -c "
    echo marker > $V/pending/spike1d-not-a-txid
    echo changed > $V/armed-spike1d/pre
    echo new > $V/armed-spike1d/new
    mkdir $V/bin-spike1d && cp /bin/true $V/bin-spike1d/hostgraph
" ; say "session exit $?"
TX=$($BIN list --state-dir "$SD" --json | python3 -I -c 'import json,sys; print(json.load(sys.stdin)[0]["txid"])')
say "== show --all"
$BIN show --state-dir "$SD" "$TX" --all
say "== events on /var/lib/hostgraph (op, path, class fields, before)"
python3 -I - "$SD/tx/$TX/events.jsonl" <<'EOF'
import json, sys
for line in open(sys.argv[1]):
    e = json.loads(line)
    paths = [e.get(k) for k in ("path", "to") if isinstance(e.get(k), str)]
    if any(p.startswith("/var/lib/hostgraph") for p in paths):
        b = e.get("before") or {}
        print(e["op"], " ".join(paths), "record_only" if e.get("record_only") else "",
              "before.sha256=" + b.get("sha256", "-") if b else "no before", "prior" if "prior" in e else "")
EOF
say "== undo/ holds the original of armed-spike1d/pre?"
grep -rl "before the session" "$SD/tx/$TX/undo" >/dev/null 2>&1 && say "RESULT 1d copied: yes" || say "RESULT 1d copied: no"
say "== rollback --dry-run -v"
$BIN rollback --state-dir "$SD" "$TX" --dry-run -v; say "rollback --dry-run exit $?"
say "RESULT 1d plan lines naming /var/lib/hostgraph: $($BIN rollback --state-dir "$SD" "$TX" --dry-run -v 2>&1 | grep -c /var/lib/hostgraph)"
rm -rf $V/bin-spike1d
say "== the same writes with the default state dir (the guard)"
$BIN trace --state-dir $V -- sh -c "
    echo marker > $V/pending/spike1d-not-a-txid; echo \"pending: \$?\"
    echo changed > $V/armed-spike1d/pre; echo \"armed: \$?\"
    mkdir $V/bin-spike1d; echo \"bin: \$?\"
" 2>&1; say "session exit $?"
TX2=$($BIN list --json | python3 -I -c 'import json,sys; print(json.load(sys.stdin)[0]["txid"])')
say "RESULT 1d guard with the default state dir: $(grep -c '"op":"denied"' $V/tx/$TX2/events.jsonl) denied events"
$BIN show "$TX2" --all | tail -n 8
# The default-dir session is the spike's own: removed with its directory.
rm -rf "$V/tx/$TX2"
