# Unattended rollback (phase 3 step 4, D17): the account files are forced
# too. `useradd` (and a password) in the session, `usermod` outside it
# after: passwd and shadow conflict and are forced back; the report names
# the user, never the password hash (stdout, the JSON report, meta.json).
# useradd and usermod also rewrite passwd-, shadow-, ... (not access
# objects: skipped, exit 4); every account file is put back at the end.
source "$E2E/lib.sh"
setup rb-unattended-accounts
U=hgu-e2e
id "$U" > /dev/null 2>&1 && die "user $U exists before the test"
mkdir -p "$S/accounts"
for f in passwd group shadow gshadow passwd- group- shadow- gshadow- subuid subgid subuid- subgid-; do
    [ -e "/etc/$f" ] && cp -a "/etc/$f" "$S/accounts/$f"
done
CLEANUP_HOOK='for f in "$S"/accounts/*; do [ -e "$f" ] && cat "$f" > "/etc/${f##*/}"; done'

hg -- sh -c "useradd -M -s /usr/sbin/nologin $U && echo '$U:Hg-e2e-Secret-1' | chpasswd" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "session failed"; }
TX=$(basename "$(txdir)")
HASH=$(grep "^$U:" /etc/shadow | cut -d: -f2)
case $HASH in '$'*) ;; *) die "no password hash for $U: '$HASH'" ;; esac
usermod -c "changed after the session" -e 2099-12-31 "$U"

rc=0; rb "$TX" --unattended expired --json > "$S/rb.json" 2> "$S/rb.err" || rc=$?
cat "$S/rb.err"
[ $rc = 4 ] || { cat "$S/rb.json"; die "exit $rc, want 4"; }
grep -q "^  forced back /etc/passwd: the line of $U differed" "$S/rb.err" || die "passwd: the user is not named"
grep -q "^  forced back /etc/shadow: the line of $U differed" "$S/rb.err" || die "shadow: the user is not named"
! grep "^$U:" /etc/passwd /etc/shadow || die "$U is still there"
RID=$(ls "$STATE/tx" | LC_ALL=C sort | tail -n 1)
for f in "$S/rb.json" "$S/rb.err" "$STATE/tx/$RID/meta.json" "$STATE/tx/$RID/events.jsonl"; do
    ! grep -qF "$HASH" "$f" || die "the password hash is in $f"
done
python3 - "$STATE/tx/$RID/meta.json" "$U" <<'PY' || die "meta.json"
import json, sys
m = json.load(open(sys.argv[1]))
acc = {a["path"]: a["names"] for a in m["unattended"]["accounts"]}
assert acc.get("/etc/passwd") == [sys.argv[2]] and acc.get("/etc/shadow") == [sys.argv[2]], acc
PY
echo "passwd and shadow forced back; the user named, the hash nowhere"
