#!/usr/bin/env bash
# E2E runner. Runs scenarios as root directly on this host (the sandbox VM or
# a matrix VM, never a developer workstation), then checks for leaks.
#
#   test/e2e/run.sh              all scenarios
#   test/e2e/run.sh NAME...      selected scenarios (file names without .sh)
#
# Exit 0 only if every scenario passed or was skipped (exit 77, feature not in
# this kernel), left no process and no failed unit, and the host fingerprint is unchanged.
# A binary without test hooks (a release's): the scenarios that need them
# (needhooks.sh) are refused by name, not run and not counted as passed; exit 1
# if one of them was asked for by name.
set -u
E2E=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$E2E/../.." && pwd)
export E2E ROOT
export HG_BIN=${HG_BIN:-$ROOT/zig-out/bin/hostgraph}
export HG_HELPER=${HG_HELPER:-$ROOT/zig-out/bin/hg-testhelper}
# Scratch and state dirs of all scenarios. Disk-backed on purpose: /tmp is
# tmpfs on some machines (hg-sandbox, Debian 13), where fsync is free.
export HG_E2E_DIR=${HG_E2E_DIR:-/var/tmp/hg-e2e}
# One log dir per kernel (hg-u24 runs the suite on 6.8 and on 5.15: one
# run must not delete the other's logs); latest -> the last run's.
LOGS=/var/tmp/hg-e2e-logs/$(uname -r)
export LOGS

if [ "$(id -u)" != 0 ]; then
    echo "run.sh: must run as root, on the sandbox or a matrix VM only (CLAUDE.md, invariant 8)" >&2
    exit 2
fi
for b in "$HG_BIN" "$HG_HELPER"; do
    [ -x "$b" ] || { echo "run.sh: missing $b (zig build first, or use test/remote.sh)" >&2; exit 2; }
done
command -v python3 >/dev/null || { echo "run.sh: python3 is required" >&2; exit 2; }

# A flat dir left by an older runner holds logs, not kernel dirs.
[ -e /var/tmp/hg-e2e-logs/fingerprint-before.txt ] && rm -rf /var/tmp/hg-e2e-logs
rm -rf "$LOGS" "$HG_E2E_DIR"
mkdir -p "$LOGS" "$HG_E2E_DIR"
ln -sfn "$(uname -r)" /var/tmp/hg-e2e-logs/latest
if [ "$(stat -f -c %T "$HG_E2E_DIR")" = tmpfs ]; then
    echo "run.sh: $HG_E2E_DIR is on tmpfs: fsync is free there and hides durability behaviour; set HG_E2E_DIR to a disk-backed dir" >&2
    rmdir "$HG_E2E_DIR"
    exit 2
fi
rmdir "$HG_E2E_DIR"

named=$#
if [ $# -gt 0 ]; then
    scenarios=("$@")
else
    scenarios=()
    for f in "$E2E"/scenarios/*.sh; do scenarios+=("$(basename "$f" .sh)"); done
fi

# What a binary without hooks cannot run.
need=
case $("$HG_BIN" _crypttab 2>&1) in *"built without them"*) need=$("$E2E/needhooks.sh" "${scenarios[@]}") || { echo "run.sh: needhooks.sh failed" >&2; exit 2; } ;; esac

echo "binary: $("$HG_BIN" --version)  sha256 $(sha256sum < "$HG_BIN" | cut -c1-64)"
echo "host: $(hostname)  kernel: $(uname -r)  $(. /etc/os-release && echo "$PRETTY_NAME")"
"$HG_BIN" probe | sed 's/^/  probe: /'

# Every real rollback installs the boot recovery unit (idempotent); install
# it before the fingerprint so the first rollback scenario is not a leak.
"$HG_BIN" recover --install-unit 2>&1 | sed 's/^/  /'
"$E2E/fingerprint.sh" > "$LOGS/fingerprint-before.txt"

# Test package, built from sources in the repo.
"$E2E/pkg/build.sh" "$LOGS/pkg" > "$LOGS/pkg-build.log" 2>&1 || { echo "run.sh: building hostgraph-testpkg failed:"; cat "$LOGS/pkg-build.log"; exit 1; }
export HG_TESTPKG_DEB="$LOGS/pkg/hostgraph-testpkg.deb"   # 1.0; 2.0 next to it

# The host's ssh units before the first scenario; then each scenario's
# "after" is the next one's "before", so no change falls between two.
. "$E2E/hostunits.sh"
hu_before=$(hostunits_take)
case $hu_before in *unreadable*) echo "run.sh: cannot read the host's ssh units: $hu_before" >&2; exit 2 ;; esac

# The processes before the first scenario: one that a scenario leaves
# running fails it by name (procleft.py), as a leak would the run.
PROCS=$LOGS/procs-before.txt
python3 "$E2E/procleft.py" take "$PROCS" && cp "$PROCS" "$PROCS.start" || { echo "run.sh: cannot list the processes" >&2; exit 2; }

# The failed units before the first scenario: a new one after a scenario
# fails it by name. One that makes a failed unit on purpose resets it itself.
units_failed() { systemctl list-units --all --failed --plain --no-legend --full 2> /dev/null | awk '{print $1}' | LC_ALL=C sort; }
uf_before=$(units_failed)

pass=0; fail=0; skip=0; refused=0; failed=()
for s in "${scenarios[@]}"; do
    f="$E2E/scenarios/$s.sh"
    if [ ! -f "$f" ]; then echo "FAIL  $s (no such scenario)"; fail=$((fail+1)); failed+=("$s"); continue; fi
    if grep -qxF -- "$s" <<< "$need"; then
        echo "REFUSED  $s: needs the test hooks, and this binary was built without them"
        refused=$((refused+1))
        continue
    fi
    start=$(date +%s.%N)
    # A scenario may need more than 300 s: a `# timeout: SECONDS` line.
    tmo=$(sed -n 's/^# timeout: \([0-9][0-9]*\)$/\1/p' "$f" | head -n 1)
    timeout --kill-after=10 "${tmo:-300}" bash "$f" > "$LOGS/$s.log" 2>&1
    rc=$?
    dur=$(awk -v a="$start" -v b="$(date +%s.%N)" 'BEGIN{printf "%.1fs", b-a}')
    hu_after=$(hostunits_take)
    if [ "$hu_after" != "$hu_before" ]; then
        hu_diff=$(diff <(echo "$hu_before") <(echo "$hu_after") | grep '^[<>]')
        if hu_why=$(hostunits_reason "$s"); then
            echo "note  $s changed the host's ssh units, as listed ($hu_why)"
        else
            { echo "FAIL: the host's ssh units changed during this scenario (< before, > after; test/e2e/hostunits.sh); its own exit code: $rc"
              echo "$hu_diff"; } >> "$LOGS/$s.log"
            rc="host ssh changed, own exit $rc"
        fi
    fi
    hu_before=$hu_after
    if ! pl=$(python3 "$E2E/procleft.py" left "$PROCS" 2>&1); then
        { echo "FAIL: processes left running by this scenario (test/e2e/procleft.py); its own exit code: $rc"
          echo "$pl"; } >> "$LOGS/$s.log"
        rc="processes left, own exit $rc"
    fi
    uf_after=$(units_failed)
    uf_new=$(LC_ALL=C comm -13 <(echo "$uf_before") <(echo "$uf_after"))
    if [ -n "$uf_new" ]; then
        { echo "FAIL: units failed since this scenario began (systemctl list-units --failed); its own exit code: $rc"
          echo "$uf_new"; } >> "$LOGS/$s.log"
        rc="failed units left, own exit $rc"
    fi
    uf_before=$uf_after
    case $rc in
        # A scenario's `REPORT: ` lines (counts, tables) follow its result,
        # so they reach the driver's log too.
        0) echo "PASS  $s ($dur)"; pass=$((pass+1)); sed -n 's/^REPORT: /    /p' "$LOGS/$s.log" ;;
        77) echo "SKIP  $s ($dur): $(tail -n 1 "$LOGS/$s.log")"; skip=$((skip+1)) ;;
        *) echo "FAIL  $s (exit $rc, $dur)"; fail=$((fail+1)); failed+=("$s")
           sed 's/^/    | /' "$LOGS/$s.log" | tail -n 40 ;;
    esac
done

rm -rf "$HG_E2E_DIR"
"$E2E/fingerprint.sh" > "$LOGS/fingerprint-after-raw.txt"
# fingerprint.ignore "appear:" keys: dropped from the end fingerprint only
# when the start one lacks the key (a module loaded during the suite); a
# changed value of a key that was there is still a leak.
APPEAR=$(sed -n 's/^appear: //p' "$E2E/fingerprint.ignore" | paste -sd '|') awk '
    function key(l) { sub(/ = .*/, "", l); return l }
    NR == FNR { if (ENVIRON["APPEAR"] != "" && $0 ~ ENVIRON["APPEAR"]) had[key($0)] = 1; next }
    ENVIRON["APPEAR"] != "" && $0 ~ ENVIRON["APPEAR"] && !(key($0) in had) { next }
    { print }' "$LOGS/fingerprint-before.txt" "$LOGS/fingerprint-after-raw.txt" > "$LOGS/fingerprint-after.txt"
leak=0
if ! diff -u "$LOGS/fingerprint-before.txt" "$LOGS/fingerprint-after.txt" > "$LOGS/fingerprint.diff"; then
    leak=1
    echo "LEAK  host state changed during the suite:"
    sed 's/^/    | /' "$LOGS/fingerprint.diff" | head -n 60
fi

if ! python3 "$E2E/procleft.py" left "$PROCS.start" > "$LOGS/procs-left.txt" 2>&1; then
    leak=1
    echo "LEAK  processes of the suite still running (pid cgroup command):"
    sed 's/^/    | /' "$LOGS/procs-left.txt" | head -n 40
fi

echo "summary: $pass passed, $fail failed, $skip skipped, $refused refused (test hooks), leak check $([ $leak = 0 ] && echo clean || echo FAILED)  (logs: $LOGS)"
# Machine-readable, for the matrix summary (test/remote.sh with several targets).
echo "HGSUMMARY host=$(hostname) kernel=$(uname -r) pass=$pass fail=$fail skip=$skip refused=$refused leak=$([ $leak = 0 ] && echo clean || echo failed)"
[ $fail = 0 ] && [ $leak = 0 ] && { [ $refused = 0 ] || [ $named = 0 ]; }
