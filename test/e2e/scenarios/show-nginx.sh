# `show` for people (docs/events.md -> Derived views): a real session that
# installs nginx, sets kernel parameters, and breaks nginx with a typo. Its
# summary fits a 24-row, 80-column terminal, the prompt after it included;
# it has the header and the last line; its list names what the person changed
# (nginx.conf, the sysctl.d file) before what dpkg left; what it does not list
# is counted, and the counts are those of the log. One count of originals in
# the session's end line, `show`, `show --files` and --json, with files and
# kernel parameters in one session. The same after its rollback, by `last`.
# Installs nginx on the machine and takes it away with `rollback last`.
source "$E2E/lib.sh"
setup show-nginx
shell_home
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1
CACHE=/var/cache/apt/archives
[ -z "$(dpkg-query -W -f '${db:Status-Status}' nginx 2> /dev/null)" ] || die "nginx is known to dpkg here"
[ -z "$(ss -Hltn 'sport = :80')" ] || die "port 80 is in use"
SOMAX=$(cat /proc/sys/net/core/somaxconn) REUSE=$(cat /proc/sys/net/ipv4/tcp_tw_reuse)
ls $CACHE > "$S/debs"
nginx_cleanup() {
    # A check that failed left the session as it is: its rollback first.
    [ -n "${DONE:-}" ] || [ ! -d "$STATE/tx" ] || rb last --force > /dev/null 2>&1
    systemctl reset-failed nginx.service 2> /dev/null
    if dpkg-query -W nginx > /dev/null 2>&1; then systemctl stop nginx; apt-get purge -y -q nginx nginx-common > /dev/null 2>&1; fi
    rm -f /etc/sysctl.d/99-hgt-nginx.conf
    echo "$SOMAX" > /proc/sys/net/core/somaxconn
    echo "$REUSE" > /proc/sys/net/ipv4/tcp_tw_reuse
    ls $CACHE | grep -vxFf "$S/debs" | sed "s|^|$CACHE/|" | grep '\.deb$' | xargs -r rm -f
}
CLEANUP_HOOK=nginx_cleanup
apt-get install -d -y -q nginx > "$S/download.out" 2>&1 || { apt-get update -q && apt-get install -d -y -q nginx; } > "$S/download.out" 2>&1 ||
    { cat "$S/download.out"; die "cannot download nginx"; }
ptyrun <<'PY' > "$S/pty.out" 2>&1 || { tail -40 "$S/pty.out"; die "the session"; }
ENV["DEBIAN_FRONTEND"], ENV["NEEDRESTART_SUSPEND"] = "noninteractive", "1"
p = begin()
p.expect(PROMPT)
p.line("apt-get install -y -q --no-download nginx")
p.expect(PROMPT, timeout=180)
run(p, r"printf 'net.core.somaxconn = 65535\nnet.ipv4.tcp_tw_reuse = 1\n' > /etc/sysctl.d/99-hgt-nginx.conf && sysctl -q --system")
run(p, "sed -i 's/768;/65535/' /etc/nginx/nginx.conf")
p.line("systemctl restart nginx")
p.expect(PROMPT, timeout=60)
p.line("exit 0")
assert p.wait() == 0
open(S + "/end.txt", "w").write(p.transcript())
PY
TX=$(basename "$(txdir)")
export TX

check() {
    python3 - "$1" <<'PY'
import json, os, re, subprocess, sys
S, STATE, TX, HG = (os.environ[k] for k in ("S", "STATE", "TX", "HG_BIN"))
def show(*a):
    r = subprocess.run([HG, "show", *a, "--state-dir", STATE], capture_output=True, text=True, env=dict(os.environ, LANG="C.UTF-8", LC_ALL=""))
    assert r.returncode == 0, r
    return r.stdout
out = show("last")
print(out)
lines = out.splitlines()
assert out == show(TX), "last is another transaction"
# 24 rows with the prompt's, 80 columns.
assert len(lines) + 1 <= 24, f"{len(lines)} lines"
assert max(map(len, lines)) <= 80, max(lines, key=len)
assert lines[0].startswith(f"session  {TX}  shell, finished"), lines[0]
last = next(i for i, l in enumerate(lines) if l.startswith(f"hostgraph show {TX[-6:]} --files"))
rest = lines[last + 1:]
assert (rest == []) if sys.argv[1] == "before" else (len(rest) == 1 and rest[0].startswith("rolled back by ")), rest

ev = [json.loads(l) for l in open(f"{STATE}/tx/{TX}/events.jsonl")]
j = json.loads(show(TX, "--json"))
# The count of originals, by hand from --json's paths.
n = sum(p["original_saved"] for p in j["paths"])
keys = [p for p in j["paths"] if p["path"].startswith("/proc/sys/")]
assert keys and any(p["original_saved"] for p in keys) and any(p["original_saved"] for p in j["paths"] if p not in keys), "no files and keys in one session"
word = f"{n} original{'' if n == 1 else 's'} saved"
end = re.search(r"session \w{6} ended.*", open(S + "/end.txt").read()).group(0)
assert re.search(rf"\b{word}\b", end), (word, end)
for a in ([], ["--files"], ["--all"]):
    assert re.search(rf"(?m)^changes .*\b{word}\b", show(TX, *a)), (a, word)
assert j["originals_saved"] == n, j["originals_saved"]

# What it lists, and the counts of what it does not.
flat = re.sub(r"\n {9}", " ", out)
assert re.search(r"(?m)^packages .*\bnginx ", flat), flat
assert re.search(r"(?m)^units .*\bnginx\.service failed enabled\b", flat), flat
assert "net.core.somaxconn " in flat and "→ 65535" in flat, flat
wrote = {e["key"]: e for e in ev if e["op"] == "sysctl"}
fin = {e["path"]: e for e in ev if e["op"] == "final"}
same = [p for p in keys if p["unchanged_now"]]
m = re.search(r"(\d+) keys? written with (?:its|their) current value \(--all\)", flat)
if sys.argv[1] == "before":
    assert same and m and int(m.group(1)) == len(same), (len(same), m and m.group(0))
assert m and int(m.group(1)) + flat.count("→") == len(wrote), (m.group(0), flat.count("→"), len(wrote))
m = re.search(r"(?m)^files +(\d+) new, (\d+) changed: (.*)$", flat)
sysp = [p for p in j["paths"] if p["class"] == "system" and p not in keys]
new = [p for p in sysp if p["change"] == "created"]
assert (int(m.group(1)), int(m.group(2))) == (len(new), len(sysp) - len(new)), (m.group(0), len(new), len(sysp))
assert sum(int(x) for x in re.findall(r"(\d+) in /", m.group(3))) == len(sysp), m.group(0)
for c in {p["class"] for p in j["paths"]} - {"system", "app-data"}:
    k = sum(p["class"] == c for p in j["paths"])
    assert re.search(rf"(?m)^others .*\b{c} {k}\b", flat), (c, k)
# The list has what a person typed, before what the row "packages" explains.
listed = [l.split()[1] for l in lines if re.match(r"  \S  /", l)]
print("listed:", listed)
typed = ["/etc/nginx/nginx.conf", "/etc/sysctl.d/99-hgt-nginx.conf"]
assert set(typed) <= set(listed), listed
last_ev = {}
for e in ev:
    if e["op"] not in ("exec", "identity", "final", "held"):
        last_ev[e.get("path")] = last_ev[e.get("to")] = e
dpkg = ["dpkg" in last_ev[p]["chain"] for p in listed]
assert dpkg == sorted(dpkg), list(zip(listed, dpkg))
full = show(TX, "--files")
assert "/etc/nginx/nginx.conf" in full and "/proc/sys/net/core/somaxconn" in full, full
PY
}
check before || die "the summary"
rb last > "$S/rb.out" 2>&1 || { cat "$S/rb.out"; die "rollback last: exit $?"; }
grep -q "^rolling back ${TX##*-} " "$S/rb.out" || grep -q "$TX" "$S/rb.out" || { cat "$S/rb.out"; die "rollback last did not name $TX"; }
DONE=1
[ -z "$(dpkg-query -W -f '${db:Status-Status}' nginx 2> /dev/null)" ] || die "nginx is still installed"
check after || die "the summary after the rollback"
