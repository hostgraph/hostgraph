# A write to events.jsonl or try.jsonl that is cut short (a full disk; here
# RLIMIT_FSIZE on the supervisor for one event): the log has whole lines only.
#   cut      the half line is cut off: that call fails, the next one is recorded
#            whole, and the rollback puts everything back
#   broken   it cannot be cut off (an append-only log): every later call fails,
#            none is done unrecorded
#   damaged  a line damaged later: rollback.sh made from that log says so and
#            ends with exit 4; the binary refuses by hand
#   try      half a line at the end of try.jsonl (a power loss) is cut off by
#            the next record
# timeout: 120
source "$E2E/lib.sh"
setup log-half-line
W=$S/w
CLEANUP_HOOK='chattr -a "$STATE"/tx/*/events.jsonl 2> /dev/null || true'
cat > "$S/s.py" <<'EOF'
import glob, os, resource, sys, time
log = max(glob.glob(sys.argv[1] + "/tx/*/events.jsonl"))
sup, inf = os.getppid(), resource.RLIM_INFINITY
def w(f):
    try: open(f, "w").write("new\n"); print(f, "written", flush=True)
    except OSError as e: print(f, "errno", e.errno, flush=True)
w("a")
if sys.argv[2] == "broken": # (by the scenario: the session may not touch the log)
    open("../want", "w").close()
    while not os.path.exists("../have"): time.sleep(0.05)
resource.prlimit(sup, resource.RLIMIT_FSIZE, (os.stat(log).st_size + 150, inf))
w("b")
resource.prlimit(sup, resource.RLIMIT_FSIZE, (inf, inf))
w("c")
EOF
session() { # LEG: TX, out
    rm -rf "$W"
    mkdir -p "$W"
    for f in a b c; do echo old > "$W/$f"; done
    rm -f "$S/want" "$S/have"
    [ "$1" != broken ] || (for _ in $(seq 100); do [ ! -e "$S/want" ] || break; sleep 0.1; done; chattr +a "$STATE/tx/$(hg_newtx)/events.jsonl"; : > "$S/have") &
    (cd "$W" && trap '' XFSZ && hg --risk-zone none -- python3 "$S/s.py" "$STATE" "$1") > "$S/$1.out" 2>&1 || true
    TX=$(hg_newtx)
}
back() { [ "$(cat "$W/a" "$W/b" "$W/c" | tr '\n' ' ')" = "old old old " ]; }
whole() { python3 -c 'import json, sys
for l in open(sys.argv[1], "rb"): json.loads(l); assert l.endswith(b"\n")' "$1"; }

session cut
grep -qx "b errno 5" "$S/cut.out" && grep -qx "c written" "$S/cut.out" || { bad "cut: $(cat "$S/cut.out")"; }
whole "$STATE/tx/$TX/events.jsonl" || bad "cut: the log has half a line"
cp -a "$W" "$S/w.new"
rb "$TX" > "$S/rb.out" 2>&1 && back || { bad "cut, by hand"; cat "$S/rb.out"; }
session cut
sh "$STATE/tx/$TX/rollback.sh" > "$S/rb.out" 2>&1 && back || { bad "cut, by rollback.sh"; cat "$S/rb.out"; }

session broken
chattr -a "$STATE/tx/$TX/events.jsonl"
grep -qx "b errno 5" "$S/broken.out" && grep -qx "c errno 5" "$S/broken.out" && [ "$(cat "$W/b" "$W/c")" = "old
old" ] || bad "broken: $(cat "$S/broken.out")"

session whole
TD=$STATE/tx/$TX
python3 - "$TD/events.jsonl" <<'EOF'
import sys
ls = open(sys.argv[1], "rb").read().splitlines(True)
i = max(i for i, l in enumerate(ls) if b'/w/c"' in l and b'"before":{' in l)
ls[i] = ls[i][:40] + b"\n"
open(sys.argv[1], "wb").write(b"".join(ls))
EOF
rb "$TX" --script > "$S/script.out" 2>&1 || bad "damaged: --script: $(cat "$S/script.out")"
sh "$TD/rollback.sh" --skip-conflicts > "$S/rb.out" 2>&1 && rc=0 || rc=$?
[ $rc = 4 ] && grep -q "the session's log is damaged (1 line)" "$S/rb.out" || { bad "damaged, rollback.sh: exit $rc, want 4"; cat "$S/rb.out"; }
rb "$TX" > "$S/rb.out" 2>&1 && rc=0 || rc=$?
[ $rc = 2 ] || { bad "damaged, by hand: exit $rc, want 2"; cat "$S/rb.out"; }

if [ "$(cat /proc/1/comm)" = systemd ]; then
    source "$E2E/trynet.sh"
    CLEANUP_HOOK="$CLEANUP_HOOK; tn_disarm || true"
    echo old > "$W/a"
    "$HG_BIN" try --state-dir "$STATE" --risk-zone none --checks none --test-confirm-ms 5000 -- sh -c "echo new > $W/a; printf '{\"v\":1,\"se' >> \$(ls -d $STATE/tx/* | tail -n 1)/try.jsonl" > "$S/try.out" 2>&1 || true
    TX=$(hg_newtx)
    [ -e "$STATE/tx/$TX/try.jsonl" ] || die "try: $(cat "$S/try.out")"
    tn_wait 40 "try: not rolled back" grep -q '"type":"rolled_back"' "$STATE/tx/$TX/try.jsonl"
    whole "$STATE/tx/$TX/try.jsonl" || bad "try: try.jsonl has half a line: $(cat "$STATE/tx/$TX/try.jsonl")"
fi
no_bad
