# Package files from a kept .deb (D24, test/e2e/cases/pkg-member.sh): a
# file the package ships under a local diversion: the live path is the
# diversion's target (div.bin.distrib), its member the package's name.
# Binary and rollback.sh.
source "$E2E/lib.sh"
setup rb-pkg-divert
pkg_setup
source "$E2E/cases/pkg-member.sh"
member_case divert
member_owned
