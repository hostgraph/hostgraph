#!/usr/bin/env bash
# A reset right after a session (docs/rollback.md -> On disk first): a
# package installed in a session, the machine reset (sysrq b, no sync) as
# soon as hostgraph returns, then the rollback. Manual: resets the machine,
# needs the package archive. Run on the driver:
#   test/crash/reset-session.sh ALIAS hand|try [PKG]
# hand: `trace`, the rollback by a person after the boot. try: `try`, reset
# before its deadline; the boot units roll it back.
# Prints the exit code or the unattended rollback's end, and what is left;
# exit 0: exit code 0 and the host as before. What it needed is removed,
# except when something is left (PKG and /var/tmp/hg-reset stay to look at).
set -euo pipefail
[ $# -ge 2 ] || { sed -n '2,13p' "$0"; exit 2; }
alias=$1 mode=$2 pkg=${3:-nginx}
R=/root/hostgraph W=/var/tmp/hg-reset
on() { ssh -o ConnectTimeout=5 -o ServerAliveInterval=5 -o ServerAliveCountMax=3 "$alias" "$@"; }
# The host: packages, units, /etc, every file with the package's name.
state="dpkg-query -W -f '\${Package} \${Version} \${db:Status-Abbrev}\n'; systemctl list-unit-files --no-legend | grep -v '\.scope ' | sort
    find /etc ! -name 'hostgraph-*' -printf '%p %y %m %U %G %l\n' | sort; find /etc -type f ! -name 'hostgraph-*' -exec sha256sum {} + | sort
    find / -xdev \( -path /var/tmp -o -path /var/log -o -path /var/cache -o -path /var/lib/hostgraph \) -prune -o -name '*$pkg*' -printf '%p %s %m %T@\n' | sort"
boot() { on cat /proc/sys/kernel/random/boot_id 2> /dev/null; }

b0=$(boot)
on "! dpkg-query -W $pkg 2> /dev/null && [ ! -e $W ] && [ -z \"\$(ls /var/lib/hostgraph/pending /var/lib/hostgraph/armed | grep -v :)\" ] && mkdir -p $W" ||
    { echo "$alias: $pkg is installed, $W exists, or a rollback is pending"; exit 2; }
on "export DEBIAN_FRONTEND=noninteractive; ls /var/cache/apt/archives > $W/archives; apt-get install -y --download-only $pkg > /dev/null 2>&1; { $state; } > $W/before; cp $R/zig-out/bin/hostgraph $W/; $W/hostgraph recover --install-unit > /dev/null; sync"
case $mode in
hand) cmd="trace --state-dir $W/state --" ;;
try) cmd="try --state-dir $W/state --confirm 10m --checks none --no-keepalive --" ;;
*) exit 2 ;;
esac
# The ssh connection dies with the machine.
on "export DEBIAN_FRONTEND=noninteractive; $W/hostgraph $cmd apt-get install -y $pkg < /dev/null > $W/session.out 2>&1; echo 1 > /proc/sys/kernel/sysrq; echo b > /proc/sysrq-trigger" > /dev/null 2>&1 || true
for i in $(seq 100); do
    b=$(boot) && [ -n "$b" ] && [ "$b" != "$b0" ] &&
        on "st=\$(timeout 20 systemctl is-system-running --wait); case \$st in running | degraded) ;; *) exit 1 ;; esac
            [ -z \"\$(ls /var/lib/hostgraph/pending /var/lib/hostgraph/armed | grep -v :)\" ]" 2> /dev/null && break
    sleep 3
done
on "set -u; cd $W; tx=\$(ls state/tx | sort | head -n 1); bad=0
    echo \"session: \$(grep -o '\"status\":\"[a-z]*\"' state/tx/\$tx/meta.json)\"
    if [ $mode = hand ]; then
        ./hostgraph rollback --state-dir $W/state \$tx > rb.out 2>&1; rc=\$?
        echo \"rollback by hand: exit \$rc\"; tail -n 3 rb.out; [ \$rc = 0 ] || { bad=1; grep -c CONFLICT rb.out; }
    else
        cat state/tx/\$tx/decision; tail -n 1 state/tx/\$tx/try.jsonl
        grep -q '\"type\":\"rolled_back\".*\"exit_code\":0[,}]' state/tx/\$tx/try.jsonl || bad=1
    fi
    { $state; } > after
    diff before after > left || { bad=1; echo 'left:'; head -n 40 left; }
    [ \$bad = 0 ] && echo 'left: nothing' && ls /var/cache/apt/archives | grep -vxFf archives | (cd /var/cache/apt/archives && xargs -r rm --) && cd / && rm -rf $W; exit \$bad"
