# Package files from a kept .deb (D24, test/e2e/cases/pkg-member.sh): a
# file shipped beneath an aliased directory (./lib/... on a merged-/usr
# host) is captured at its canonical path (/usr/lib/...) and comes back
# from its member. Binary and rollback.sh.
source "$E2E/lib.sh"
setup rb-pkg-alias
pkg_setup
source "$E2E/cases/pkg-member.sh"
member_case alias
member_owned
