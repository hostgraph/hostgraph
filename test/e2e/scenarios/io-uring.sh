# io_uring bypasses seccomp, so io_uring_setup is denied with EPERM.
source "$E2E/lib.sh"
setup io-uring
out=$(hg -- "$H" io-uring) || die "io_uring_setup was not denied with EPERM: $out"
echo "$out" | grep -q 'errno=1$' || die "unexpected: $out"
