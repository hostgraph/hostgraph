# Session end's download of a .deb is cancelled once a rollback of the
# session starts: nothing optional delays an unattended rollback (a
# `try`'s deadline). The mirror hangs: a private apt source
# (--test-apt-config, never the host's sources) whose .deb is a FIFO, so
# `apt-get download` blocks until its 60 s limit. The session upgrades
# the test package with big.bin over --max-copy-size, so its end fetches
# the 1.0 .deb; while it waits (the root has exited, meta.json says
# finished), `rollback --unattended expired` starts: it writes
# `rollback-started` in the session's directory, the download is killed,
# session end finishes and records why there is no .deb, and the
# rollback runs (big.bin: original not saved, exit 4). Timed from the
# rollback's start to its summary line (the lateness a deadline would
# see).
# Part 2: the rollback's own end. With the 1.0 .deb in apt's cache
# (nothing to fetch at session end) the unattended rollback puts big.bin
# back from its member, overwriting the 2.0 file it cannot save, so its
# end fetches the 2.0 .deb (D24, for a rollback of it) from the same
# hanging mirror (`rollback --test-apt-config`). That comes after the
# report and the marker's removal: timed to the summary line and to the
# exit (the download's 60 s limit).
source "$E2E/lib.sh"
setup pkg-fetch-cancel
pkg_setup
command -v apt-get > /dev/null || skip "no apt-get"
dpkg -i "$PKGS/hostgraph-testpkg_1.0_all.deb" > /dev/null
systemctl stop hostgraph-testpkg.service
rm -f /var/cache/apt/archives/hostgraph-testpkg_1.0_all.deb

R=$S/repo
A=$S/apt
mkdir -p "$R" "$A/lists/partial" "$A/cache/archives/partial" "$A/none"
cp "$PKGS/hostgraph-testpkg_1.0_all.deb" "$PKGS/hostgraph-testpkg_2.0_all.deb" "$R/"
(
    cd "$R"
    for v in 1.0 2.0; do
        dpkg-deb -f hostgraph-testpkg_${v}_all.deb
        echo "Filename: ./hostgraph-testpkg_${v}_all.deb"
        echo "Size: $(stat -c %s hostgraph-testpkg_${v}_all.deb)"
        echo "SHA256: $(sha256sum < hostgraph-testpkg_${v}_all.deb | cut -d' ' -f1)"
        echo
    done
) > "$R/Packages"
{
    echo "Dir::Etc::SourceList \"$A/sources.list\";"
    echo "Dir::Etc::SourceParts \"$A/none\";"
    echo "Dir::State::Lists \"$A/lists\";"
    echo "Dir::Cache \"$A/cache\";"
} > "$S/apt.conf"
echo "deb [trusted=yes] file:$R ./" > "$A/sources.list"
APT_CONFIG=$S/apt.conf apt-get update -q > "$S/update.out" 2>&1 || { cat "$S/update.out"; die "apt-get update of the private source failed"; }
rm "$R/hostgraph-testpkg_1.0_all.deb" "$R/hostgraph-testpkg_2.0_all.deb"
mkfifo "$R/hostgraph-testpkg_1.0_all.deb" "$R/hostgraph-testpkg_2.0_all.deb"

hg --max-copy-size 1048576 --test-apt-config "$S/apt.conf" -- dpkg -i --force-confold "$PKGS/hostgraph-testpkg_2.0_all.deb" > "$S/session.out" 2>&1 &
SPID=$!
for _ in $(seq 300); do grep -q '^hostgraph: fetching hostgraph-testpkg 1.0 ' "$S/session.out" && break; sleep 0.1; done
grep -q '^hostgraph: fetching hostgraph-testpkg 1.0 ' "$S/session.out" || { cat "$S/session.out"; die "session end did not start the download"; }
TX=$(basename "$(txdir)")
sleep 2 # the download is under way
t0=$(date +%s%N)
rb "$TX" --unattended expired --test-apt-config "$S/apt.conf" > "$S/rb.out" 2>&1 &
RBPID=$!
t1=
for _ in $(seq 1200); do
    if grep -q '^rolled back' "$S/rb.out"; then t1=$(date +%s%N); break; fi
    kill -0 $RBPID 2>/dev/null || break
    sleep 0.05
done
[ -n "$t1" ] || t1=$(date +%s%N)
rc=0
wait $RBPID || rc=$?
t2=$(date +%s%N)
wait $SPID || true
[ $rc = 4 ] || { cat "$S/rb.out"; die "rollback exit $rc, wanted 4 (big.bin not saved)"; }
[ -z "$(ls /var/lib/hostgraph/pending 2>/dev/null)" ] || die "a pending marker is left"
grep -q '^hostgraph: hostgraph-testpkg 1.0: no .deb kept (download cancelled: a rollback of the session started)' "$S/session.out" || { cat "$S/session.out"; die "no line for the cancelled download"; }
ms=$(((t1 - t0) / 1000000))
ems=$(((t2 - t0) / 1000000))
echo "rollback with the stop: $ms ms to its summary, $ems ms to its exit (the session end's download alone would have waited up to 60 s)"
[ $ms -lt 20000 ] || { cat "$S/rb.out"; die "the rollback took $ms ms to its summary: it waited for a download"; }
python3 - "$STATE/tx/$TX/meta.json" << 'PY' || die "meta.json packages.debs"
import json, sys
[d] = json.load(open(sys.argv[1]))['packages']['debs']
assert d['deb'] is None and d['error'] == 'download cancelled: a rollback of the session started', d
PY

TX1=$TX

# Part 2: the rollback's own end fetches from the hanging mirror, after
# its summary and the marker's removal, with its locks released (the
# state dir's and dpkg's): during the download a person's commands run
# (list, show, a rollback of another transaction, dpkg's lock), output
# recorded; `--script` of the rollback refuses while it keeps.
# Part 1 left big.bin as 2.0's file (its original was not saved): 1.0
# again first, so the original is the 1.0 member (size and mtime match).
# Without it, part 2 passed only when the two builds' big.bin got the
# same mtime second (hg-u24 6.8, bd26afb: they did not).
dpkg -i "$PKGS/hostgraph-testpkg_1.0_all.deb" > /dev/null
systemctl stop hostgraph-testpkg.service
cp "$PKGS/hostgraph-testpkg_1.0_all.deb" /var/cache/apt/archives/
systemctl reset-failed hostgraph-testpkg.service > /dev/null 2>&1 || true
hg --max-copy-size 1048576 --test-apt-config "$S/apt.conf" -- dpkg -i --force-confold "$PKGS/hostgraph-testpkg_2.0_all.deb" > "$S/session2.out" 2>&1 || { cat "$S/session2.out"; die "2: session failed"; }
rm -f /var/cache/apt/archives/hostgraph-testpkg_1.0_all.deb
systemctl stop hostgraph-testpkg.service
TX=$(basename "$(txdir)")
t0=$(date +%s%N)
"$HG_BIN" rollback --state-dir "$STATE" "$TX" --unattended expired --test-apt-config "$S/apt.conf" > "$S/rb2.out" 2>&1 &
RBPID=$!
t1= tm= seen=
for _ in $(seq 2400); do
    # The marker: seen once, then its removal timed.
    if [ -n "$(ls /var/lib/hostgraph/pending 2>/dev/null)" ]; then seen=1; elif [ -n "$seen" ] && [ -z "$tm" ]; then tm=$(date +%s%N); fi
    if [ -z "$t1" ] && grep -q '^packages: keeping hostgraph-testpkg 2.0' "$S/rb2.out"; then t1=$(date +%s%N); break; fi
    kill -0 $RBPID 2>/dev/null || break
    sleep 0.05
done
[ -n "$t1" ] || { cat "$S/rb2.out"; die "2: no line for the rollback end's download"; }
sleep 1
RID=$(ls "$STATE/tx" | LC_ALL=C sort | tail -n 1)
[ -e "$STATE/tx/$RID/keeping" ] || { cat "$S/rb2.out"; die "2: no keeping mark during the download"; }
w() { # name, command...: run during the download, timed, output kept
    local n=$1 c0 c1 rc=0; shift
    c0=$(date +%s%N); "$@" > "$S/w-$n.out" 2>&1 || rc=$?; c1=$(date +%s%N)
    echo "  during the download: $n: exit $rc, $(((c1 - c0) / 1000000)) ms: $(head -c 300 "$S/w-$n.out" | tr '\n' '|')"
    eval "rc_$n=$rc"
}
echo "2: commands while the rollback's end downloads (its locks released):"
w list "$HG_BIN" list --state-dir "$STATE"
w show "$HG_BIN" show --state-dir "$STATE" "$RID"
w other "$HG_BIN" rollback --state-dir "$STATE" "$TX1"
w dpkglock python3 -c 'import fcntl; f=open("/var/lib/dpkg/lock-frontend","w"); fcntl.lockf(f, fcntl.LOCK_EX | fcntl.LOCK_NB); print("dpkg lock-frontend free")'
w script "$HG_BIN" rollback --state-dir "$STATE" "$RID" --script
[ $rc_list = 0 ] && [ $rc_show = 0 ] || die "2: list or show failed during the download"
# It ran (its plan, not a wait for a lock): 0 or 4, or 3 since the
# reinstall of 1.0 above made big.bin a conflict for session 1's plan.
case $rc_other in 0 | 3 | 4) grep -q '^rolling back ' "$S/w-other.out" ;; *) false ;; esac || die "2: a rollback of another transaction did not run during the download (exit $rc_other)"
[ $rc_dpkglock = 0 ] || die "2: dpkg's lock is held during the download"
[ $rc_script = 2 ] && grep -q "is still keeping .debs at its end (pid $RBPID)" "$S/w-script.out" || die "2: --script of the keeping rollback: exit $rc_script"
kill -0 $RBPID 2>/dev/null || die "2: the rollback ended before the commands were done (the download did not hang)"
rc=0
wait $RBPID || rc=$?
t2=$(date +%s%N)
[ $rc = 0 ] || { cat "$S/rb2.out"; die "2: rollback exit $rc"; }
[ -n "$tm" ] || die "2: the marker was not seen removed before the download"
[ -e "$STATE/tx/$RID/keeping" ] && die "2: the keeping mark is left"
grep -qx "  /usr/share/hostgraph-testpkg/big.bin  (hostgraph-testpkg 1.0)" "$S/rb2.out" || { cat "$S/rb2.out"; die "2: big.bin not from the package archive"; }
grep -q '^packages: hostgraph-testpkg 2.0: no .deb kept (.*): a rollback of this rollback cannot put /usr/share/hostgraph-testpkg/big.bin back; to repair after one: apt-get install --reinstall hostgraph-testpkg=2.0$' "$S/rb2.out" || { cat "$S/rb2.out"; die "2: the rollback's end does not say what it could not keep"; }
sl=$(grep -n '^rolled back' "$S/rb2.out" | cut -d: -f1)
kl=$(grep -n '^packages: keeping hostgraph-testpkg 2.0' "$S/rb2.out" | cut -d: -f1)
[ "$kl" -gt "$sl" ] || { cat "$S/rb2.out"; die "2: the download comes before the summary"; }
echo "2: the rollback's end: the marker gone after $(((tm - t0) / 1000000)) ms, the download from $(((t1 - t0) / 1000000)) ms, exit after $(((t2 - t0) / 1000000)) ms (the hanging mirror's 60 s)"
[ $(((tm - t0) / 1000000)) -lt 20000 ] || die "2: the marker waited for the download"

# Part 3: a rollback of the rollback while its end downloads: the
# download stops (rollback-started in its directory), the rollback of it
# waits for that end (10 s at most), and then runs: big.bin (2.0) has no
# .deb kept, exit 4, the repair command named.
dpkg --purge hostgraph-testpkg > /dev/null 2>&1 || true
dpkg -i "$PKGS/hostgraph-testpkg_1.0_all.deb" > /dev/null
systemctl stop hostgraph-testpkg.service
cp "$PKGS/hostgraph-testpkg_1.0_all.deb" /var/cache/apt/archives/
hg --max-copy-size 1048576 --test-apt-config "$S/apt.conf" -- dpkg -i --force-confold "$PKGS/hostgraph-testpkg_2.0_all.deb" > "$S/session3.out" 2>&1 || { cat "$S/session3.out"; die "3: session failed"; }
rm -f /var/cache/apt/archives/hostgraph-testpkg_1.0_all.deb
systemctl stop hostgraph-testpkg.service
TX=$(basename "$(txdir)")
"$HG_BIN" rollback --state-dir "$STATE" "$TX" --unattended expired --test-apt-config "$S/apt.conf" > "$S/rb3.out" 2>&1 &
RBPID=$!
for _ in $(seq 600); do grep -q '^packages: keeping hostgraph-testpkg 2.0' "$S/rb3.out" && break; sleep 0.05; done
grep -q '^packages: keeping hostgraph-testpkg 2.0' "$S/rb3.out" || { cat "$S/rb3.out"; die "3: no download at the rollback's end"; }
RID=$(ls "$STATE/tx" | LC_ALL=C sort | tail -n 1)
sleep 1
c0=$(date +%s%N)
rc=0
"$HG_BIN" rollback --state-dir "$STATE" "$RID" > "$S/rbrb3.out" 2>&1 || rc=$?
c1=$(date +%s%N)
rc1=0
wait $RBPID || rc1=$?
[ $rc1 = 0 ] || { cat "$S/rb3.out"; die "3: the first rollback exit $rc1"; }
grep -q '^packages: hostgraph-testpkg 2.0: no .deb kept (download cancelled: a rollback of the session started)' "$S/rb3.out" || { cat "$S/rb3.out"; die "3: the first rollback's download was not cancelled"; }
[ $rc = 4 ] || { cat "$S/rbrb3.out"; die "3: the rollback of the rollback: exit $rc, want 4"; }
grep -q 'apt-get install --reinstall hostgraph-testpkg=2.0' "$S/rbrb3.out" || { cat "$S/rbrb3.out"; die "3: no repair command for big.bin"; }
[ "$(dpkg-query -W -f '${Version}' hostgraph-testpkg)" = 2.0 ] || die "3: not back at 2.0"
echo "3: a rollback of the rollback during its end's download: $(((c1 - c0) / 1000000)) ms (the download cut short)"
[ $(((c1 - c0) / 1000000)) -lt 30000 ] || die "3: the rollback of the rollback waited for the download"
echo "pkg-fetch-cancel ok"
