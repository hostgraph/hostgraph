# Helpers of the try-unread-* scenarios: Hostgraph's own files that are
# there and cannot be read (docs/notes.md -> Hostgraph's own files that
# cannot be read). Source it after lib.sh's `setup` and trynet.sh.
#
#   unread FILE   FILE is there and every open fails (ELOOP: a link to
#                 itself; the real one is .FILE.aside, a name the lists of
#                 markers skip); unlink and a rename over it still work
#   leg NAME      run leg_NAME in a shell of its own; what fails is
#                 collected: one run names every leg that fails
#   legs_done     fails if a leg did
#   backstop      one run of what hostgraph-try.timer starts
#   disarm TX     the marker of TX away (removals here have a literal
#                 directory and a checked name)
F=$E/f
FAILED=
unread() { # at once: a rename over it, never a moment without it
    # (mv refuses: the link leads to the file it is to replace.)
    python3 - "${1%/*}" "${1##*/}" <<'PY'
import os, sys
os.chdir(sys.argv[1]); n = sys.argv[2]
if os.path.exists(n): os.link(n, "." + n + ".aside")
os.symlink(n, "." + n + ".loop"); os.rename("." + n + ".loop", n)
PY
    ! cat "$1" > /dev/null 2>&1 || die "$1 can still be read"
}
disarm() { rm -f "/var/lib/hostgraph/armed/${1:?}" "/var/lib/hostgraph/armed/.${1:?}.aside"; }
leg() {
    local rc=0
    echo orig > "$F"
    # A subshell with set -e of its own (not in an || list, which turns it off).
    set +e
    (trap - EXIT; set -e; "leg_$1")
    rc=$?
    set -e
    [ $rc = 0 ] || { FAILED="$FAILED $1"; echo "leg $1: FAILED (rc $rc)"; running; }
    legs_clean
}
# What of Hostgraph runs, and where it waits: for a leg that failed.
running() {
    local p
    for p in $(pgrep -x hostgraph) $(pgrep -f 'rollback.sh'); do
        echo "  $p: $(tr '\0' ' ' < /proc/$p/cmdline 2> /dev/null | cut -c1-200) [$(cat /proc/$p/wchan 2> /dev/null)]"
    done
    true
}
# The txids of this scenario: its state dir's, and those it made in the
# default one ($S/default-tx).
my_txids() { ls "$S/state/tx" 2> /dev/null; cat "$S/default-tx" 2> /dev/null; true; }
legs_clean() {
    local id
    chattr -i /var/lib/hostgraph/armed 2> /dev/null || true
    for id in $(my_txids); do
        case $id in 20*) ;; *) continue ;; esac
        # What a failed leg's session still runs.
        [ ! -s "/sys/fs/cgroup/hostgraph/$id/cgroup.procs" ] || echo 1 > "/sys/fs/cgroup/hostgraph/$id/cgroup.kill"
        gone "/var/lib/hostgraph/armed/$id" || systemctl stop "$(tn_unit "$id")" 2> /dev/null || true
        disarm "$id"
    done
    true
}
legs_done() { [ -z "$FAILED" ] || die "legs:$FAILED"; }
backstop() { "$HG_BIN" recover --armed > "$S/backstop.out" 2>&1 || { local rc=$?; cat "$S/backstop.out"; return $rc; }; }
# started MS CMD [OPTION...]: a try of CMD (it writes f), its watcher up.
started() {
    local ms=$1 cmd=$2 out; shift 2
    TN_PREV=$(tn_newtx)
    out=$S/try.$RANDOM.out
    "$HG_BIN" try --state-dir "$STATE" --test-confirm-ms "$ms" --checks none "$@" -- sh -c "$cmd" > "$out" 2>&1 &
    tn_wait 20 "the try did not start: $(cat "$out" 2> /dev/null)" tn_watching
    TX=$(tn_newtx); TD=$STATE/tx/$TX; MARK=/var/lib/hostgraph/armed/$TX
    tn_wait 10 "no change" grep -qx new "$F"
}
clock_runs() { grep -q '"type":"clock"' "$TD/try.jsonl"; }
gone() { [ ! -e "$1" ] && [ ! -h "$1" ]; }
disarmed() { gone "$MARK"; }
kept() { grep -qx new "$F" || die "$1: the change is not kept"; }
is_orig() { grep -qx orig "$F"; }
marker_deadline() { sed -n 's/^deadline_boot_ns=//p' "$MARK" 2> /dev/null; }
has_deadline() { [ -n "$(marker_deadline)" ]; }
say() { tn_journal "$TX" | grep -q -- "$1"; }
no_pending() { ! grep -qlx "rolls_back=$TX" /var/lib/hostgraph/pending/* 2> /dev/null; }
