#!/usr/bin/env bash
# Build the release artifacts for a tagged commit.
#
#   scripts/release.sh v0.1.0-alpha.1
#
# Refuses a dirty tree, a missing tag, or a tag that is not HEAD. Builds with
# `zig build -Drelease -Dversion=0.1.0-alpha.1` (the tag without its "v") and
# writes, in zig-out/release/:
#
#   hostgraph-VERSION-x86_64-linux.tar.gz
#       hostgraph-VERSION-x86_64-linux/{hostgraph,hgr,LICENSE,NOTICE,README.md}
#   SHA256SUMS
#
# The build uses only what the commit holds: `git archive HEAD`, unpacked at
# a fixed path ($work) with its own Zig cache, because the binary's debug
# info names the source and cache directories. So the tarball is
# reproducible for a given commit and Zig install: the same paths, sorted
# names, mtime of the tagged commit, owner 0:0, fixed modes, gzip -n.
# Needs GNU tar (run it on Linux).
set -euo pipefail

die() { echo "release: $*" >&2; exit 1; }

[ $# -eq 1 ] || die "usage: scripts/release.sh vX.Y.Z[-PRE]"
tag=$1
printf '%s\n' "$tag" | grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?$' ||
    die "not a version tag: $tag (expected e.g. v0.1.0-alpha.1)"
version=${tag#v}

cd "$(git rev-parse --show-toplevel)"

[ -z "$(git status --porcelain)" ] || die "the working tree is not clean (git status)"
git rev-parse -q --verify "refs/tags/$tag" > /dev/null || die "no tag $tag (git tag -a $tag first)"
[ "$(git rev-parse "$tag^{commit}")" = "$(git rev-parse HEAD)" ] || die "tag $tag is not HEAD"

want_zig=$(cat .zig-version)
have_zig=$(zig version)
[ "$have_zig" = "$want_zig" ] || die "zig $have_zig, but .zig-version says $want_zig"
tar --version 2> /dev/null | grep -q 'GNU tar' || die "GNU tar needed"

name=hostgraph-$tag-x86_64-linux
out=$PWD/zig-out/release
work=/tmp/hostgraph-release-build
rm -rf "$out" "$work"
mkdir -p "$out/$name" "$work/src"

git archive HEAD | tar -xf - -C "$work/src"
(cd "$work/src" && ZIG_GLOBAL_CACHE_DIR=$work/cache ZIG_LOCAL_CACHE_DIR=$work/src/.zig-cache \
    zig build -Drelease "-Dversion=$version" --prefix "$work/out")
bin=$work/out/bin/hostgraph
got=$("$bin" --version)
[ "$got" = "hostgraph $version (x86_64-linux, zig $want_zig)" ] || die "unexpected --version: $got"

umask 022
install -m 0755 "$bin" "$out/$name/hostgraph"
ln -s hostgraph "$out/$name/hgr"
(cd "$work/src" && install -m 0644 LICENSE NOTICE README.md "$out/$name/")

epoch=$(git log -1 --format=%ct HEAD)
(cd "$out" && tar --sort=name --format=gnu --mtime="@$epoch" \
    --owner=0 --group=0 --numeric-owner -cf - "$name" | gzip -n -9 > "$name.tar.gz")
(cd "$out" && sha256sum "$name.tar.gz" > SHA256SUMS)
rm -rf "$work" "$out/$name"

echo "release: $out/$name.tar.gz"
(cd "$out" && ls -l "$name.tar.gz" SHA256SUMS && cat SHA256SUMS)
