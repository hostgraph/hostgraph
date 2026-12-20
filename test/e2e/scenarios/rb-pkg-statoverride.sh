# Package files from a kept .deb (D24, test/e2e/cases/pkg-member.sh): a
# file with a statoverride (0600): put back with the recorded metadata,
# not the member's mode. Binary and rollback.sh.
source "$E2E/lib.sh"
setup rb-pkg-statoverride
pkg_setup
source "$E2E/cases/pkg-member.sh"
member_case statoverride
