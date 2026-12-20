# Package files from a kept .deb (D24, test/e2e/cases/pkg-member.sh): a
# file the admin gave cap_net_raw+ep after the install: put back with
# security.capability from the uncaptured event's before.xattrs. Binary
# and rollback.sh.
source "$E2E/lib.sh"
setup rb-pkg-cap
pkg_setup
source "$E2E/cases/pkg-member.sh"
member_case cap
