"""pgwatch.py watch OUT USER: note, every 3 ms until SIGTERM, the last time a
process of USER was seen. pgwatch.py order OUT TXDIR LOG: that time against
the rollback's first change of a file (its log) and PostgreSQL's own word
for its end; exit 1 if a process outlived the first file step, or if the
server was not stopped by its own stop command and down before it."""
import json, os, pwd, re, signal, sys, time
from datetime import datetime, timezone

MUTATES = ("create", "link", "symlink", "mkdir", "rename", "unlink", "rmdir", "setattr", "chmod", "chown", "utimes", "write", "truncate")


def watch(out, user):
    uid, last, n, go = pwd.getpwnam(user).pw_uid, 0, 0, [True]
    signal.signal(signal.SIGTERM, lambda *_: go.clear())
    while go:
        k = 0
        for d in os.listdir("/proc"):
            try:
                k += d.isdigit() and os.stat("/proc/" + d).st_uid == uid
            except OSError:
                pass
        if k:
            last, n = time.time(), k
        time.sleep(0.003)
    json.dump({"last": last, "n": n}, open(out, "w"))


def order(out, txdir, log):
    w = json.load(open(out))
    first = next(e for e in map(json.loads, open(txdir + "/events.jsonl")) if e["op"] in MUTATES)
    t = datetime.fromisoformat(first["ts"].replace("Z", "+00:00")).timestamp()
    lines = [l for l in open(log, errors="replace") if re.search(r"shutdown request|database system is shut down", l)][-2:]
    down = datetime.strptime(lines[-1][:23], "%Y-%m-%d %H:%M:%S.%f").replace(tzinfo=timezone.utc).timestamp()
    hm = lambda x: datetime.fromtimestamp(x, timezone.utc).strftime("%H:%M:%S.%f")[:12]
    print("its log ends: %s" % " | ".join(l.strip()[11:] for l in lines))
    print("the last of its processes seen %s, its log says down %s, the first file step %s (%s %s): %d ms after the last process" % (hm(w["last"]), hm(down), hm(t), first["op"], first["path"], (t - w["last"]) * 1000))
    return "received fast shutdown request" in lines[0] and "is shut down" in lines[1] and down < t and 0 < w["last"] < t


if __name__ == "__main__":
    sys.exit(watch(*sys.argv[2:]) if sys.argv[1] == "watch" else not order(*sys.argv[2:]))
