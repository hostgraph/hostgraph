# dpkg -i of a local .deb with a conffile and a postinst that writes a file.
source "$E2E/lib.sh"
setup dpkg
CLEANUP_HOOK='dpkg --purge hostgraph-testpkg >/dev/null 2>&1'
if dpkg-query -W hostgraph-testpkg >/dev/null 2>&1; then die "hostgraph-testpkg already installed"; fi
export H_STATUS=$(sha /var/lib/dpkg/status)
hg -- dpkg -i "$HG_TESTPKG_DEB"
[ "$(cat /etc/hostgraph-testpkg/postinst-wrote)" = "written by postinst" ] || die "postinst did not run"
pycheck <<'PY'
conf = '/etc/hostgraph-testpkg/testpkg.conf'
# dpkg extracts to .dpkg-new and renames into place.
r = tx.one(op='rename', to=conf)
assert r['path'] == conf + '.dpkg-new' and r['to_before'] is None
assert tx.first(op='create', path=conf + '.dpkg-new')['before'] is None
# Directories are created as <dir>.dpkg-new and renamed into place.
d = tx.one(op='rename', to='/etc/hostgraph-testpkg')
assert d['path'] == '/etc/hostgraph-testpkg.dpkg-new' and d['to_before'] is None
assert tx.one(op='mkdir', path='/etc/hostgraph-testpkg.dpkg-new')['before'] is None
for f in ('one.txt', 'two.txt'):
    tx.one(op='rename', to=f'/usr/share/hostgraph-testpkg/{f}')
# The dpkg database: its original is saved before it is replaced.
_, before = tx.original('/var/lib/dpkg/status')
tx.assert_saved(before, env('H_STATUS'))
# postinst runs as a maintainer script under dpkg, and its write is recorded.
pi = [e for e in tx.find(op='exec') if e['path'].endswith('/hostgraph-testpkg.postinst')]
assert pi, 'postinst exec missing'
assert 'dpkg' in pi[0]['chain'], pi[0]['chain']
assert tx.first(op='create', path='/etc/hostgraph-testpkg/postinst-wrote')
PY
dpkg --purge hostgraph-testpkg >/dev/null
