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
# rollback runs (big.bin: original not saved, exit 4). The whole
# rollback is timed (the lateness a deadline would see).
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
cp "$PKGS/hostgraph-testpkg_1.0_all.deb" "$R/"
(
    cd "$R"
    dpkg-deb -f hostgraph-testpkg_1.0_all.deb
    echo "Filename: ./hostgraph-testpkg_1.0_all.deb"
    echo "Size: $(stat -c %s hostgraph-testpkg_1.0_all.deb)"
    echo "SHA256: $(sha256sum < hostgraph-testpkg_1.0_all.deb | cut -d' ' -f1)"
    echo
) > "$R/Packages"
{
    echo "Dir::Etc::SourceList \"$A/sources.list\";"
    echo "Dir::Etc::SourceParts \"$A/none\";"
    echo "Dir::State::Lists \"$A/lists\";"
    echo "Dir::Cache \"$A/cache\";"
} > "$S/apt.conf"
echo "deb [trusted=yes] file:$R ./" > "$A/sources.list"
APT_CONFIG=$S/apt.conf apt-get update -q > "$S/update.out" 2>&1 || { cat "$S/update.out"; die "apt-get update of the private source failed"; }
rm "$R/hostgraph-testpkg_1.0_all.deb"
mkfifo "$R/hostgraph-testpkg_1.0_all.deb"

hg --max-copy-size 1048576 --test-apt-config "$S/apt.conf" -- dpkg -i --force-confold "$PKGS/hostgraph-testpkg_2.0_all.deb" > "$S/session.out" 2>&1 &
SPID=$!
for _ in $(seq 300); do grep -q '^hostgraph: fetching hostgraph-testpkg 1.0 ' "$S/session.out" && break; sleep 0.1; done
grep -q '^hostgraph: fetching hostgraph-testpkg 1.0 ' "$S/session.out" || { cat "$S/session.out"; die "session end did not start the download"; }
TX=$(basename "$(txdir)")
sleep 2 # the download is under way
t0=$(date +%s%N)
rc=0
rb "$TX" --unattended expired > "$S/rb.out" 2>&1 || rc=$?
t1=$(date +%s%N)
wait $SPID || true
[ $rc = 4 ] || { cat "$S/rb.out"; die "rollback exit $rc, wanted 4 (big.bin not saved)"; }
grep -q '^hostgraph: hostgraph-testpkg 1.0: no .deb kept (download cancelled: a rollback of the session started)' "$S/session.out" || { cat "$S/session.out"; die "no line for the cancelled download"; }
ms=$(((t1 - t0) / 1000000))
echo "rollback with the stop: $ms ms (the download alone would have waited up to 60 s)"
[ $ms -lt 20000 ] || { cat "$S/rb.out"; die "the rollback took $ms ms: it waited for the download"; }
python3 - "$STATE/tx/$TX/meta.json" << 'PY' || die "meta.json packages.debs"
import json, sys
[d] = json.load(open(sys.argv[1]))['packages']['debs']
assert d['deb'] is None and d['error'] == 'download cancelled: a rollback of the session started', d
PY
