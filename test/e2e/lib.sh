# Sourced by every scenario. Provides:
#   setup NAME [--allow-tmpfs]
#                    per-scenario dirs: $S=$HG_E2E_DIR/NAME (scratch, state),
#                    $E=/etc/hostgraph-test/NAME; removed again on exit.
#                    Fails if the state dir is on tmpfs (fsync is free there
#                    and hides durability behaviour), unless --allow-tmpfs
#   hg ARGS...       hostgraph trace --state-dir $STATE ARGS...
#   txdir            the newest transaction dir of this scenario
#   pycheck          run python assertions from stdin (see hgcheck.py)
#   shell_home       scratch $HOME for interactive sessions; its .bashrc sets
#                    PS1='TP\$ ' (append more with `>> "$S/home/.bashrc"`)
#   ptyrun           run python from stdin with an interactive session kit:
#                    Pty (hgpty.py), begin(), run(p, line), PROMPT, ENV, S, E,
#                    STATE, HG, txdirs(), events(txdir), meta(txdir)
#   sha FILE         sha256 of a file
#   rb ARGS...       hostgraph rollback --state-dir $STATE ARGS...
#   treefp DIR [--no-mtime REL]...
#                    tree fingerprint for rollback checks (hgcheck.py treefp);
#                    directory mtimes included unless excluded
#   rbcheck DIR SCRIPT
#                    fingerprint DIR, run SCRIPT (bash) in a session, roll it
#                    back, and require DIR to be as before; $RBTX is the
#                    session's txid, $S/rb.out the rollback's output
#   linked DIR NAME...
#                    the names (relative to DIR) are one inode
#   die MSG          fail the scenario
#   skip MSG         skip the scenario (exit 77)
set -euo pipefail

H=$HG_HELPER
export H

die() { echo "FAIL: $*" >&2; exit 1; }
skip() { echo "skip: $*"; exit 77; }
sha() { sha256sum "$1" | cut -d' ' -f1; }

setup() {
    NAME=$1
    local allow_tmpfs=0
    [ "${2:-}" = --allow-tmpfs ] && allow_tmpfs=1
    S=${HG_E2E_DIR:-/var/tmp/hg-e2e}/$NAME
    E=/etc/hostgraph-test/$NAME
    STATE=$S/state
    export NAME S E STATE
    rm -rf "$S" "$E"
    mkdir -p "$S" "$E"
    trap cleanup EXIT
    if [ $allow_tmpfs = 0 ] && [ "$(stat -f -c %T "$S")" = tmpfs ]; then
        die "$S is on tmpfs; use a disk-backed HG_E2E_DIR or setup $NAME --allow-tmpfs"
    fi
}

cleanup() {
    local rc=$?
    if [ -n "${CLEANUP_HOOK:-}" ]; then eval "$CLEANUP_HOOK" || true; fi
    chattr -R -i -a "$E" 2>/dev/null || true
    rm -rf "$S" "$E"
    rmdir /etc/hostgraph-test 2>/dev/null || true
    rmdir "${HG_E2E_DIR:-/var/tmp/hg-e2e}" 2>/dev/null || true
    exit $rc
}

hg() { "$HG_BIN" trace --state-dir "$STATE" "$@"; }

# txids sort in creation order (millisecond timestamp first).
txdir() { ls -d "$STATE"/tx/* | LC_ALL=C sort | tail -n 1; }

pycheck() {
    python3 -c '
import os, sys
sys.path.insert(0, os.environ["E2E"])
from hgcheck import *
tx = Tx(sys.argv[1])
code = sys.stdin.read()
try:
    exec(compile(code, "<scenario check>", "exec"))
except AssertionError as e:
    print("assertion failed:", e, file=sys.stderr)
    print("events:", file=sys.stderr)
    tx.dump(sys.stderr)
    sys.exit(1)
print("checks ok:", tx.dir)
' "$(txdir)"
}

shell_home() {
    mkdir -p "$S/home"
    printf '%s\n' "PS1='TP\\\$ '" > "$S/home/.bashrc"
}

ptyrun() {
    python3 -c '
import json, os, re, sys
sys.path.insert(0, os.environ["E2E"])
from hgpty import Pty
S, E, STATE, HG = (os.environ[k] for k in ("S", "E", "STATE", "HG_BIN"))
ENV = {"HOME": S + "/home", "TERM": "dumb", "SHELL": "/bin/bash", "LANG": "C.UTF-8",
       "PATH": os.path.dirname(HG) + ":/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"}
# The full prompt inside a session: marker + the scratch .bashrc prompt.
PROMPT = r"\[hgr [0-9a-f]{6}\] TP# "
def begin(env=None, args=()):
    return Pty([HG, "begin", "--state-dir", STATE, *args], env=env or ENV, cwd=S)
def run(p, line, prompt=None):
    p.line(line)
    p.expect(prompt or PROMPT)
def txdirs():
    d = os.path.join(STATE, "tx")
    return sorted(os.path.join(d, x) for x in os.listdir(d)) if os.path.isdir(d) else []
def events(t):
    return [json.loads(l) for l in open(os.path.join(t, "events.jsonl"))]
def meta(t):
    return json.load(open(os.path.join(t, "meta.json")))
code = sys.stdin.read()
exec(compile(code, "<scenario>", "exec"))
'
}

rb() { "$HG_BIN" rollback --state-dir "$STATE" "$@"; }
treefp() { python3 "$E2E/hgcheck.py" treefp "$@"; }

linked() {
    local dir=$1 n first=
    shift
    for n in "$@"; do
        [ -n "$first" ] || first=$(stat -c %d:%i "$dir/$n")
        [ "$(stat -c %d:%i "$dir/$n")" = "$first" ] || die "$dir: $* are not one inode ($n: $(stat -c %d:%i "$dir/$n"), $1: $first)"
    done
}

rbcheck() {
    local dir=$1 script=$2 rc=0
    treefp "$dir" > "$S/rb-before.fp"
    hg -- bash -c "$script" || die "session [$script] failed"
    RBTX=$(basename "$(txdir)")
    rb "$RBTX" > "$S/rb.out" 2>&1 || rc=$?
    if [ $rc != 0 ]; then cat "$S/rb.out"; die "rollback of [$script] exit $rc"; fi
    if ! treefp "$dir" | diff "$S/rb-before.fp" - >&2; then
        cat "$S/rb.out"
        die "tree differs after rolling back [$script]"
    fi
}
