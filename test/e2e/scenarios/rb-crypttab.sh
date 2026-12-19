# R5's passphrase check (phase 3 step 5; docs/rollback.md -> The boot
# split): the binary (`hostgraph _crypttab`, bootsplit.needsPassphrase)
# and rollback.sh (`needs_passphrase`) on the same cases, the table the
# unit tests use (`_crypttab --cases`). Nothing outside the scenario's
# directory is read but /etc/hostname and /dev/urandom (key files that
# exist).
source "$E2E/lib.sh"
setup rb-crypttab
printf 'x1\n' > "$S/x"
hg -- sh -c "echo x2 > $S/x" > /dev/null 2>&1 || die "session failed"
SH=$(txdir)/rollback.sh
[ -f "$SH" ] || die "no rollback.sh"
sed -n '/^needs_passphrase() {/,/^}/p' "$SH" > "$S/np.sh"
[ -s "$S/np.sh" ] || die "no needs_passphrase in rollback.sh"
"$HG_BIN" _crypttab --cases > "$S/cases.txt" || die "_crypttab --cases"
n=0
while IFS= read -r line; do
    case $line in '' | '#'*) continue ;; esac
    want=${line%%|*}
    rest=${line#*|}
    ct=${rest%%|*}
    cmd=${rest#*|}
    f=$S/crypttab
    rm -f "$f"
    [ "$ct" = ABSENT ] || printf '%b' "$ct" > "$f"
    got=$("$HG_BIN" _crypttab "$f" "$cmd") || die "_crypttab failed on: $line"
    case $got in ok) zig=ok ;; ask*) zig=ask ;; *) die "_crypttab said '$got'" ;; esac
    if NP_CRYPTTAB=$f NP_CMDLINE=$cmd sh -c ". '$S/np.sh'; set -f; needs_passphrase"; then shv=ask; else shv=ok; fi
    [ "$zig" = "$want" ] || die "binary: '$line': $got, want $want"
    [ "$shv" = "$want" ] || die "rollback.sh: '$line': $shv, want $want"
    n=$((n + 1))
done < "$S/cases.txt"
[ $n -ge 20 ] || die "only $n cases"
echo "the binary and rollback.sh agree with the table on $n cases"
