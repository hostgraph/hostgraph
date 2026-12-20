# Package files from a kept .deb (D24, test/e2e/cases/pkg-member.sh):
# two names of one inode in the package: each name gets its step (a copy
# of the member; the names are separate files after the rollback, a
# known limit), both with the 1.0 content. Binary and rollback.sh.
source "$E2E/lib.sh"
setup rb-pkg-hardlink
pkg_setup
source "$E2E/cases/pkg-member.sh"
member_case hardlink
