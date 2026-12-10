# Rollback across directory renames: changes beneath renamed directories, a
# directory moved into a new directory that is then renamed, a directory
# renamed back and forth, and a rename into a directory that is then
# removed by name of its parent.
source "$E2E/lib.sh"
setup rb-dirrename
D=$E/t
case_() {
    base
    echo "--- $1"
    rbcheck "$D" "$1"
}
source "$E2E/cases/rb-dirrename.sh"
