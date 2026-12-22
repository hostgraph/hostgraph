# Random sequences against the rules of the session's end (test/e2e/
# gen-end.py; docs/rollback.md -> The session's end): a session, what it
# leaves running, somebody else's edits, a killed supervisor, refused,
# interrupted and partial rollbacks, a later boot, the binary and
# rollback.sh. 300 sequences, the seed printed (HG_GEN_SEED, HG_GEN_COUNT
# and HG_GEN_JOBS to choose).
# timeout: 1500
source "$E2E/lib.sh"
setup rb-end-gen
command -v nsenter > /dev/null || skip "no nsenter"
CLEANUP_HOOK='for n in $(ip netns list | sed -n "s/^\(hgt-gen-[0-9]*\).*/\1/p"); do ip netns del $n; done; pkill -f "^sh $S/g/q[0-9]*/left.sh" 2> /dev/null; grep -l "^state_dir=$S/" /var/lib/hostgraph/pending/* 2> /dev/null | xargs -r rm -f'
python3 "$E2E/gen-end.py" --bin "$HG_BIN" --dir "$S/g" --count "${HG_GEN_COUNT:-300}" --jobs "${HG_GEN_JOBS:-8}" ${HG_GEN_SEED:+--seed $HG_GEN_SEED} || die "a rule is broken (above; the same sequence: gen-end.py --seed SEED --count 1)"
