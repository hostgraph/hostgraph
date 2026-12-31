# Random sessions on few names (hard links, renames, swaps, directories), rolled back in
# every way, a part of them killed and run again: test/e2e/rbrandom.py, a fixed seed.
# Longer runs, on a test machine:
#   HG_BIN=... HG_HELPER=... python3 -I test/e2e/rbrandom.py DIR SEED N [FIRST]
# timeout: 600
source "$E2E/lib.sh"
setup rb-random
python3 -I "$E2E/rbrandom.py" "$S/r" 1 150
echo "rb-random ok"
