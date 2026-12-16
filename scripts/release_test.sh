#!/bin/sh
# Tests scripts/release.sh: a copy of it runs in a private git repository holding this tree's
# avin.hocon, .gitignore, version.avin and an examples/ubuntu-vps directory, with a stub in place of the
# compiler and of otool (release_stub.sh), so nothing is built and no tag, release or formula is
# involved. The script refuses a dirty tree, a version that is not three numbers, an avin.hocon whose
# package version is another, a version.avin whose `val version` is another (each says which is wrong),
# an executable that says another version, a build that fails, a library outside /usr/lib/, a failing
# `check` of the example, a staging directory with a file too many, and an --out inside the tree;
# what it writes is the tarball and its logs, and it makes no tag.
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/fettle-release-test.XXXXXX") || exit 1
work=$(cd "$work" && pwd)
failed=0
trap 'rm -rf "$work"' EXIT

fail() {
    echo "FAIL: $1"
    failed=1
}

g() { git -c user.name=test -c user.email=test@example.invalid -c core.hooksPath=/dev/null -c commit.gpgsign=false "$@"; }

version=$(grep -o 'version = "[^"]*"' "$root/avin.hocon" | sed -n 1p | sed 's/.*"\(.*\)"/\1/')
[ -n "$version" ] || fail "cannot read the version of $root/avin.hocon"
source=dev/avinlang/fettle/version/version.avin

# tree NAME: a committed copy of what a release reads, as $work/NAME/tree.
tree() {
    tree="$work/$1/tree"
    out="$work/$1/out"
    mkdir -p "$tree/scripts" "$tree/$(dirname "$source")" "$tree/examples/ubuntu-vps"
    cp "$root/avin.hocon" "$root/.gitignore" "$tree/"
    cp "$root/$source" "$tree/$source"
    printf 'an example\n' > "$tree/examples/ubuntu-vps/inventory.fettle"
    cp "$here/release.sh" "$tree/scripts/release.sh"
    cp "$here/release_stub.sh" "$work/$1/stub.sh"
    chmod +x "$work/$1/stub.sh"
    g -C "$tree" init -q
    g -C "$tree" add -A
    g -C "$tree" commit -q -m tree
}

# release NAME VERSION [MODE [SAYS]]: runs the copied script in the tree of that name, with a build
# whose executable says the version SAYS (VERSION when left out); $got is its status.
release() {
    STUB_VERSION=${4:-$2} STUB_MODE=${3:-} AVIN="$work/$1/stub.sh" OTOOL="$work/$1/stub.sh" \
        sh "$work/$1/tree/scripts/release.sh" "$2" --out "$out" > "$work/$1/said" 2>&1
    got=$?
}

said() { grep -q -- "$2" "$work/$1/said" || fail "$1: the output has no line \`$2\`"; }

# refused NAME STEP: the run failed at that step and wrote no tarball.
refused() {
    [ "$got" != 0 ] || fail "$1: exit status 0, wanted a refusal"
    said "$1" "^step $2: exit [1-9]"
    [ -z "$(ls "$out"/*.tar.gz 2>/dev/null)" ] || fail "$1: a tarball was written"
}

# A good run: every step passes, the tarball holds fettle-V/ and fettle-V/fettle, and the end of the
# output has the hash and the commands that come next.
tree good
release good "$version"
[ "$got" = 0 ] || fail "good: exit status $got, wanted 0"
tarball="$out/fettle-$version-darwin-arm64.tar.gz"
if [ -f "$tarball" ]; then
    tar -tzf "$tarball" | sed 's|/$||' | LC_ALL=C sort > "$work/good/listed"
    printf 'fettle-%s\nfettle-%s/fettle\n' "$version" "$version" | LC_ALL=C sort > "$work/good/wanted"
    diff "$work/good/wanted" "$work/good/listed" || fail "good: the tarball's files are not fettle-$version/fettle"
    sha=$(shasum -a 256 "$tarball" | sed 's/ .*//')
    said good "^tarball: $tarball\$"
    said good "^sha256: $sha\$"
    said good "sha256 \"$sha\""
else
    fail "good: no tarball $tarball"
fi
for s in 01-tree 02-version 03-build 04-executable 05-libraries 06-example 07-staged 08-package; do
    said good "^step $s: exit 0\$"
done
said good "gh release create v$version .* --repo fettleops/fettle --target $(g -C "$tree" rev-parse HEAD) --title \"fettle $version\" --notes-file"
said good "/Users/ed/dev/fettleops/homebrew-tap/Formula/fettle.rb"
said good "version \"$version\""
said good "brew update"
said good "brew upgrade fettle"
said good "brew test fettle"
said good "fettle --version"
[ -z "$(g -C "$tree" tag)" ] || fail "good: a tag was made"
[ -z "$(g -C "$tree" status --porcelain)" ] || fail "good: the tree was changed"
[ -f "$out/logs/03-build.log" ] || fail "good: no log of the build step"

# An untracked file makes the tree unclean: refused before anything is built.
tree untracked
printf 'not committed\n' > "$tree/extra.txt"
release untracked "$version"
refused untracked 01-tree
said untracked "extra.txt"
grep -q "^step 03-build" "$work/untracked/said" && fail "untracked: it built an unclean tree"

# So does a tracked file that was changed.
tree changed
printf '\n' >> "$tree/avin.hocon"
release changed "$version"
refused changed 01-tree

# A version that is not avin.hocon's, or not three numbers.
tree version
release version 99.0.1
refused version 02-version
said version "avin.hocon gives the package version"
release version "$version.1"
refused version 02-version
release version v"$version"
refused version 02-version
release version 1.2
refused version 02-version

# avin.hocon right, version.avin left behind: the refusal names version.avin.
tree cliold
awk '/^val version: string = /{print "val version: string = \"0.0.0\""; next} {print}' "$tree/$source" > "$work/cliold/version.avin"
cp "$work/cliold/version.avin" "$tree/$source"
g -C "$tree" commit -q -a -m cli
release cliold "$version"
refused cliold 02-version
said cliold "version.avin gives \`val version\` \`0.0.0\`"
grep -q "^step 03-build" "$work/cliold/said" && fail "cliold: it built with the versions disagreeing"

# version.avin right, avin.hocon left behind: the refusal names avin.hocon.
tree hoconold
release hoconold 99.0.1
refused hoconold 02-version
said hoconold "avin.hocon gives the package version \`$version\`, not 99.0.1"

# The package's version is its block's, on one line or several, wherever a dependency's is.
tree manifest
printf 'dependencies {\n  ssh { git = "g", version = "99.0.1" }\n}\n\npackage {\n  name = "fettle"\n  version = "7.8.9"\n}\n' > "$tree/avin.hocon"
awk '/^val version: string = /{print "val version: string = \"7.8.9\""; next} {print}' "$tree/$source" > "$work/manifest/version.avin"
cp "$work/manifest/version.avin" "$tree/$source"
g -C "$tree" commit -q -a -m manifest
release manifest 99.0.1
refused manifest 02-version
release manifest 7.8.9
[ "$got" = 0 ] || fail "manifest: exit status $got, wanted 0"
[ -f "$out/fettle-7.8.9-darwin-arm64.tar.gz" ] || fail "manifest: no tarball"

# An executable that says another version.
tree stale
release stale "$version" plain 0.0.0
refused stale 04-executable
said stale "fettle 0.0.0"

# A build that fails keeps its exit status, and its last lines are shown.
tree build
release build "$version" fail
[ "$got" = 4 ] || fail "build: exit status $got, wanted 4"
refused build 03-build
said build "stub: the build failed"

# A library outside /usr/lib/ is named.
tree dylib
release dylib "$version" dylib
refused dylib 05-libraries
said dylib "/opt/homebrew/lib/libssh.4.dylib"

# A `check` of the example that fails keeps its status.
tree badcheck
release badcheck "$version" badcheck
[ "$got" = 3 ] || fail "badcheck: exit status $got, wanted 3"
refused badcheck 06-example

# A file in the staging directory beside fettle.
tree extra
release extra "$version" extra
refused extra 07-staged
said extra "fettle.dSYM"

# --out inside the tree, where the logs would make it unclean; and no --out, or no version.
tree inside
out="$tree/dist"
release inside "$version"
[ "$got" = 2 ] || fail "inside: exit status $got, wanted 2"
[ ! -e "$tree/dist" ] || fail "inside: it wrote into the tree"
sh "$tree/scripts/release.sh" "$version" > "$work/inside/said" 2>&1
[ $? = 2 ] || fail "usage: no --out was not refused with 2"
said inside "^usage: scripts/release.sh <version> --out <dir>"
sh "$tree/scripts/release.sh" --out "$work/inside/out" > "$work/inside/said" 2>&1
[ $? = 2 ] || fail "usage: no version was not refused with 2"

if [ "$failed" = 0 ]; then
    echo "release script: ok"
fi
exit "$failed"
