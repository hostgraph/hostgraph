# The input of a network action (nft rules) cannot be written whole: the action has failed
# and says so; the tool is not run with a part of it. The next run does it.
source "$E2E/lib.sh"
setup rb-net-input
command -v nsenter > /dev/null || skip "no nsenter"
command -v nft > /dev/null || skip "no nft"
netns_setup
nsrun nft -f - <<'EOF'
table inet hgt {
    chain c {
        type filter hook input priority 0; policy accept;
        tcp dport 22 accept
        tcp dport 80 drop
    }
}
EOF
nsrun nft -s list ruleset > "$S/before"
nshg -- nft flush chain inet hgt c > "$S/o" 2>&1 || { cat "$S/o"; die "session"; }
nsrun nft -s list ruleset > "$S/left"
TX=$(hg_newtx)
# The rollback's directory, before its network part.
nsrb "$TX" --test-crash-at before-net > "$S/o" 2>&1 || true
R=$(grep -l "\"rolls_back\":\"$TX\"" "$STATE"/tx/*/meta.json); R=${R%/meta.json}
mkdir -p "$R/net"
for i in 0 1 2 3; do ln -s /dev/full "$R/net/action-$i.txt"; done
rc=0; nsrb "$TX" > "$S/out" 2>&1 || rc=$?
cat "$S/out"
[ $rc != 0 ] || die "exit 0 with an action that could not run"
grep -q "cannot write its input" "$S/out" || die "the reason is not named"
nsrun nft -s list ruleset | cmp -s - "$S/left" || die "the rules were changed with a part of the input"
rm "$R"/net/action-*.txt
rc=0; nsrb "$TX" > "$S/out" 2>&1 || rc=$?
[ $rc = 0 ] || { cat "$S/out"; die "the next run: exit $rc"; }
nsrun nft -s list ruleset | diff "$S/before" - || die "the rules are not back"
echo "an input that cannot be written: the action failed, the rules untouched; then back"
