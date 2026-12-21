#!/usr/bin/env python3
"""`confirm` aimed at a `try`'s deadline (scenario try-race).

Each round: a `try` with a short deadline (--test-confirm-ms) changes
$E/f, then `confirm --from-any` is started at the deadline plus an offset.
The offset follows a staircase (later after a confirmation, earlier after
an expiry), so the rounds gather where the two meet. Per round:

- exactly one decision file (`decision`), kind confirmed or expired;
- try.jsonl holds exactly one record of that kind and none of the other;
- the actions match it: confirmed, the file keeps the session's content,
  no rollback transaction, no `rolled_back`; expired, the file is back,
  one rollback transaction, `rolled_back` with exit 0;
- the messages match it: confirm exits 0 saying "confirmed", or non-zero
  saying "too late"; the watcher's journal has the rollback's first line
  only when expired, and "was confirmed at TS" (the decision's TS) or
  nothing about it when confirmed;
- the marker is gone and the watcher's unit inactive.

MODE `person` (Q2): a person's `hostgraph rollback TX` instead of the
deadline (far away), `confirm` started at an offset from it. The
decision is `confirmed` or `requested`: confirmed, the rollback refuses
("was confirmed at ... first") while confirm still finishes (the marker
there), nothing rolled back; or, started once confirm has finished, it
is an ordinary rollback of the confirmed session (no reason, no
`rolled_back` in try.jsonl), started after the `confirmed` record
(counted apart: `confirmed, then rolled back`); requested, the
rollback (reason `requested`) puts the file back and records
`rolled_back`, confirm says "too late: rolled back by" or "too late:
rolling back since", try.jsonl has one `requested` and no `expired`, the
watcher's journal "rollback requested at TS".

Usage: tryrace.py HG_BIN STATE FILE ROUNDS CONFIRM_MS [deadline|person]
"""

import json
import os
import random
import subprocess
import sys
import time

HG, STATE, F = sys.argv[1], sys.argv[2], sys.argv[3]
ROUNDS, CMS = int(sys.argv[4]), int(sys.argv[5])
MODE = sys.argv[6] if len(sys.argv) > 6 else "deadline"
PERSON = MODE == "person"
LOSE = "requested" if PERSON else "expired"
ARMED = "/var/lib/hostgraph/armed"


def die(msg):
    print("FAIL: " + msg, file=sys.stderr)
    sys.exit(1)


def boot_ns():
    return time.clock_gettime_ns(time.CLOCK_BOOTTIME)


def records(txdir):
    try:
        with open(os.path.join(txdir, "try.jsonl")) as fh:
            return [json.loads(l) for l in fh if l.strip()]
    except FileNotFoundError:
        return []


def decision(txdir):
    try:
        with open(os.path.join(txdir, "decision")) as fh:
            return dict(l.split("=", 1) for l in fh.read().splitlines() if "=" in l)
    except FileNotFoundError:
        return None


def txids():
    d = os.path.join(STATE, "tx")
    return set(os.listdir(d)) if os.path.isdir(d) else set()


def meta(t):
    with open(os.path.join(STATE, "tx", t, "meta.json")) as fh:
        return json.load(fh)


def journal(unit):
    subprocess.run(["journalctl", "--sync"], capture_output=True)
    r = subprocess.run(["journalctl", "-u", unit, "-o", "cat", "--no-pager"], capture_output=True, text=True)
    return r.stdout


def wait_for(cond, secs, what):
    end = time.monotonic() + secs
    while time.monotonic() < end:
        v = cond()
        if v:
            return v
        time.sleep(0.02)
    die(what)


def unit_active(unit):
    return subprocess.run(["systemctl", "is-active", "--quiet", unit]).returncode == 0


bias_ms = 0.0 if PERSON else -60.0
counts = {"confirmed": 0, LOSE: 0}
offsets = {"confirmed": [], LOSE: []}
for rnd in range(ROUNDS):
    with open(F, "w") as fh:
        fh.write("orig\n")
    before = txids()
    t = subprocess.run(
        [HG, "try", "--checks", "none", "--state-dir", STATE, "--test-confirm-ms", str(CMS), "--", "sh", "-c", f"echo r{rnd} > {F}"],
        capture_output=True, text=True)
    if t.returncode != 0:
        die(f"round {rnd}: try failed ({t.returncode}): {t.stderr}")
    new = [x for x in txids() - before if meta(x).get("kind") != "rollback"]
    if len(new) != 1:
        die(f"round {rnd}: {len(new)} new sessions")
    tx = new[0]
    txdir = os.path.join(STATE, "tx", tx)
    # The deadline from the watcher's clock (start of the exit clock).
    def clock():
        for r in records(txdir):
            if r.get("type") == "clock" and r.get("source") in ("exit", "crash"):
                return r
        return None
    c = wait_for(clock, 10, f"round {rnd}: no exit clock in try.jsonl")
    deadline = int(c["start_boot_ns"]) + CMS * 1_000_000
    off_ms = bias_ms + random.uniform(-40, 40)
    rbp = None
    if PERSON:
        # The person's rollback now, confirm at the offset from it.
        wait_for(lambda: any(r.get("type") == "watcher" for r in records(txdir)), 10, f"round {rnd}: no watcher")
        at = boot_ns() + 50_000_000
        rb_at = at - int(min(0, off_ms) * 1_000_000)
        cf_at = at + int(max(0, off_ms) * 1_000_000)
        if rb_at <= cf_at:
            time.sleep(max(0, rb_at - boot_ns()) / 1e9)
            rbp = subprocess.Popen([HG, "rollback", "--state-dir", STATE, tx], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
            now = boot_ns()
            if cf_at > now:
                time.sleep((cf_at - now) / 1e9)
            cf = subprocess.run([HG, "confirm", tx, "--from-any", "--state-dir", STATE], capture_output=True, text=True)
        else:
            time.sleep(max(0, cf_at - boot_ns()) / 1e9)
            cfp = subprocess.Popen([HG, "confirm", tx, "--from-any", "--state-dir", STATE], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            now = boot_ns()
            if rb_at > now:
                time.sleep((rb_at - now) / 1e9)
            rbp = subprocess.Popen([HG, "rollback", "--state-dir", STATE, tx], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
            o, e = cfp.communicate()
            cf = subprocess.CompletedProcess(cfp.args, cfp.returncode, o, e)
        rbout = rbp.communicate(timeout=120)[0]
    else:
        at = deadline + int(off_ms * 1_000_000)
        now = boot_ns()
        if at > now:
            time.sleep((at - now) / 1e9)
        cf = subprocess.run([HG, "confirm", tx, "--from-any", "--state-dir", STATE], capture_output=True, text=True)
    cout = cf.stdout + cf.stderr
    # The round ends: marker gone, watcher done.
    wait_for(lambda: not os.path.exists(os.path.join(ARMED, tx)), 90, f"round {rnd}: the marker stays ({tx})")
    unit = "hostgraph-try-" + tx[-6:] + ".service"
    wait_for(lambda: not unit_active(unit), 30, f"round {rnd}: the watcher {unit} stays active")
    d = decision(txdir)
    if d is None or d.get("kind") not in ("confirmed", LOSE):
        die(f"round {rnd}: decision {d!r}")
    kind = d["kind"]
    recs = records(txdir)
    n = {k: sum(1 for r in recs if r.get("type") == k) for k in ("confirmed", "expired", "requested", "rolled_back")}
    others = [k for k in ("confirmed", "expired", "requested") if k != kind]
    if n[kind] != 1 or any(n[k] for k in others):
        die(f"round {rnd}: decision {kind} but try.jsonl has {n}")
    rbs = [x for x in txids() - before if meta(x).get("kind") == "rollback" and meta(x).get("rolls_back") == tx]
    with open(F) as fh:
        content = fh.read()
    j = journal(unit)
    first = f"hostgraph: {tx[-6:]}"
    if kind == "confirmed":
        if cf.returncode != 0 or "confirmed" not in cout:
            die(f"round {rnd}: confirmed, but confirm said ({cf.returncode}): {cout}")
        if not PERSON and (content != f"r{rnd}\n" or rbs or n["rolled_back"]):
            die(f"round {rnd}: confirmed, but file {content!r}, rollbacks {rbs}, rolled_back {n['rolled_back']}")
        if "rolling back (unattended)" in j:
            die(f"round {rnd}: confirmed, but the watcher's journal has a rollback:\n{j}")
        if ("was confirmed at " + d["ts"]) not in j:
            die(f"round {rnd}: the watcher's journal does not say it was confirmed at {d['ts']}:\n{j}")
        if PERSON and rbs:
            # An ordinary rollback of the confirmed session, started after
            # confirm had finished.
            m = meta(rbs[0])
            crec = [r for r in recs if r.get("type") == "confirmed"][0]
            if len(rbs) != 1 or m.get("unattended") or rbp.returncode != 0 or content != "orig\n" or n["rolled_back"]:
                die(f"round {rnd}: confirmed, then a rollback: {rbs}, meta unattended {m.get('unattended')}, exit {rbp.returncode}, file {content!r}, rolled_back {n['rolled_back']}: {rbout}")
            if m["start"] < crec["ts"]:
                die(f"round {rnd}: confirmed at {crec['ts']}, but an ordinary rollback started at {m['start']} (it should have been refused)")
            counts["confirmed, then rolled back"] = counts.get("confirmed, then rolled back", 0) + 1
        elif PERSON and (rbp.returncode == 0 or ("was confirmed at " + d["ts"]) not in rbout or "nothing was rolled back" not in rbout):
            die(f"round {rnd}: confirmed, but the person's rollback said ({rbp.returncode}): {rbout}")
        elif content != f"r{rnd}\n":
            die(f"round {rnd}: confirmed, but file {content!r}")
        bias_ms += 8
    elif PERSON:
        if cf.returncode == 0 or not ("too late: rolled back by " in cout or "too late: rolling back since" in cout):
            die(f"round {rnd}: requested, but confirm said ({cf.returncode}): {cout}")
        if rbp.returncode != 0 or "rolled back now, as at its deadline" not in rbout:
            die(f"round {rnd}: requested, but the person's rollback said ({rbp.returncode}): {rbout}")
        if content != "orig\n" or len(rbs) != 1 or n["rolled_back"] != 1:
            die(f"round {rnd}: requested, but file {content!r}, rollbacks {rbs}, rolled_back {n['rolled_back']}")
        if (meta(rbs[0]).get("unattended") or {}).get("reason") != "requested":
            die(f"round {rnd}: the rollback's reason is {meta(rbs[0]).get('unattended')}")
        rb = [r for r in recs if r.get("type") == "rolled_back"][0]
        if rb.get("exit_code") != 0 or rb.get("by") != "hostgraph rollback":
            die(f"round {rnd}: rolled_back {rb}")
        if ("rollback requested at " + d["ts"]) not in j:
            die(f"round {rnd}: the watcher's journal does not say the rollback was requested at {d['ts']}:\n{j}")
        bias_ms -= 8
    else:
        if cf.returncode == 0 or "too late" not in cout:
            die(f"round {rnd}: expired, but confirm said ({cf.returncode}): {cout}")
        if content != "orig\n" or len(rbs) != 1 or n["rolled_back"] != 1:
            die(f"round {rnd}: expired, but file {content!r}, rollbacks {rbs}, rolled_back {n['rolled_back']}")
        rb = [r for r in recs if r.get("type") == "rolled_back"][0]
        if rb.get("exit_code") != 0:
            die(f"round {rnd}: the rollback exited {rb.get('exit_code')}")
        if "rolling back (unattended)" not in j:
            die(f"round {rnd}: expired, but the watcher's journal lacks the rollback's first line:\n{j}")
        bias_ms -= 8
    counts[kind] += 1
    offsets[kind].append(round(off_ms))
    if (rnd + 1) % 25 == 0:
        print(f"  {rnd + 1} rounds: {counts}", flush=True)

print(f"REPORT: rounds {ROUNDS} ({MODE}): confirmed {counts['confirmed']}, {LOSE} {counts[LOSE]}"
      + (f" (confirmed, then rolled back: {counts.get('confirmed, then rolled back', 0)})" if PERSON else ""))
for k in ("confirmed", LOSE):
    o = sorted(offsets[k])
    if o:
        print(f"REPORT:   {k}: confirm started {o[0]}..{o[-1]} ms from the {'rollback' if PERSON else 'deadline'} (median {o[len(o)//2]})")
# Both outcomes must be well represented, else this did not test the race.
if min(counts["confirmed"], counts[LOSE]) < ROUNDS // 10:
    die(f"the rounds did not meet at the deadline: {counts}")
