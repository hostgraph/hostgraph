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
# Sequences that broke a rule once, each a defect fixed since (the seeds'
# meaning holds as long as the generator draws in the same order: a change
# of gen-end.py that breaks this needs new ones, docs/notes.md -> The
# generator's regression seeds).
REGRESSION=2018,2022,2066,2072,1039,3036,3046,3051,3269,3281,4159,4262,4277,3056,5478,6117,9131,20047,20071,20077,20095,20096
# ... and those that showed a mistake of the generator itself.
REGRESSION=$REGRESSION,1001,1002,1009,1016,1022,1025,1027,1036,2015,2041,2052,2055,3012,3117,3206,3235,4021,4274,5014,5326,5395,5446,6071,6105,6142,8032,8040,8183,20021,20062,20098,20100,20119,30102,30111,30114,30115,30145,30158,31070,26132656,8715251
gen() { python3 "$E2E/gen-end.py" --bin "$HG_BIN" --dir "$S/g" --jobs "${HG_GEN_JOBS:-8}" "$@"; }
gen --seeds $REGRESSION || die "a sequence of a fixed defect breaks a rule again (above; the same sequence: gen-end.py --seeds SEED)"
gen --count "${HG_GEN_COUNT:-300}" ${HG_GEN_SEED:+--seed $HG_GEN_SEED} || die "a rule is broken (above; the same sequence: gen-end.py --seed SEED --count 1)"
