#!/bin/sh
# Builds the release tarball of fettle: scripts/release.sh <version> --out <dir>
#
# It refuses unless the working tree is clean, <version> is three numbers, and both avin.hocon's
# package version and `val version` in dev/avinlang/fettle/version/version.avin are <version>. Then it builds
# fettle with $AVIN (default: `avin` on PATH), and checks the staged executable: `--version` prints
# exactly `fettle <version>`, `otool -L` (or $OTOOL) lists only libraries under /usr/lib/, and
# `check examples/ubuntu-vps` passes. It writes <dir>/fettle-<version>-darwin-arm64.tar.gz, whose
# top directory fettle-<version>/ holds only `fettle`, and checks the tarball's listing the same way.
# The caller runs the script under marshal: there is no marshal in it.
#
# It makes no tag, no GitHub release and no formula change: it ends by printing the tarball's
# sha256 and the commands that come next, as text. Each step prints one line with its name and exit
# code; a step's output is in <dir>/logs/<step>.log, and a failed step's last lines are printed.
repo=$(cd "$(dirname "$0")/.." && pwd) || exit 1
avin=${AVIN:-avin}
otool=${OTOOL:-otool}

usage() {
    echo "usage: scripts/release.sh <version> --out <dir>" >&2
    exit 2
}

version=""
out=""
while [ $# -gt 0 ]; do
    case "$1" in
    --out)
        [ $# -ge 2 ] || usage
        out=$2
        shift 2
        ;;
    -*) usage ;;
    *)
        [ -z "$version" ] || usage
        version=$1
        shift
        ;;
    esac
done
[ -n "$version" ] && [ -n "$out" ] || usage

# <dir> is read from where the script was started. Inside the tree it must be one git ignores, or
# the script's own logs would make the tree it checks unclean.
case "$out" in
/*) ;;
*) out="$PWD/$out" ;;
esac
case "$out/" in
"$repo"/*)
    if ! git -C "$repo" check-ignore -q "$out"; then
        echo "release.sh: --out $out is inside the tree and not ignored: name a directory outside it" >&2
        exit 2
    fi
    ;;
esac
mkdir -p "$out/logs" || exit 1
out=$(cd "$out" && pwd) || exit 1
name="fettle-$version"
asset="$name-darwin-arm64.tar.gz"
tarball="$out/$asset"
work=$(mktemp -d "${TMPDIR:-/tmp}/fettle-release.XXXXXX") || exit 1
stage="$work/stage"
bin="$stage/$name/fettle"
trap 'rm -rf "$work"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# step NAME COMMAND...: runs one step with its output in <out>/logs/NAME.log, and prints its name
# and exit code. A step that fails ends the script with that code, after its last lines.
step() {
    step_name=$1
    shift
    "$@" > "$out/logs/$step_name.log" 2>&1
    code=$?
    echo "step $step_name: exit $code"
    if [ "$code" != 0 ]; then
        tail -20 "$out/logs/$step_name.log"
        echo "release.sh: $step_name failed; its output is in $out/logs/$step_name.log"
        exit "$code"
    fi
}

check_tree() {
    dirty=$(git -C "$repo" status --porcelain) || return 1
    if [ -n "$dirty" ]; then
        echo "the working tree is not clean:"
        echo "$dirty"
        return 1
    fi
    echo "the working tree is clean, at $(git -C "$repo" rev-parse HEAD)"
}

# The version of the manifest's `package` block.
manifest_version() {
    sed -n '/^package/,/}/s/.*version = "\([^"]*\)".*/\1/p' "$repo/avin.hocon" | sed -n 1p
}

# The version the executable reports: `val version: string = "…"` of the cli package.
source_version() {
    sed -n 's/^val version: string = "\([^"]*\)".*/\1/p' "$repo/dev/avinlang/fettle/version/version.avin" | sed -n 1p
}

check_version() {
    case "$version" in
    *[!0-9.]* | .* | *. | *..*)
        echo "\`$version\` is not a version: three numbers, such as 0.1.0"
        return 1
        ;;
    esac
    case "$version" in
    *.*.*.*) echo "\`$version\` is not a version: three numbers, such as 0.1.0"; return 1 ;;
    *.*.*) ;;
    *) echo "\`$version\` is not a version: three numbers, such as 0.1.0"; return 1 ;;
    esac
    have=$(manifest_version)
    if [ "$have" != "$version" ]; then
        echo "avin.hocon gives the package version \`$have\`, not $version: change it there (and \`val version\` in"
        echo "dev/avinlang/fettle/version/version.avin), commit, and run this again"
        return 1
    fi
    echo "avin.hocon gives the package version $version"
    have=$(source_version)
    if [ "$have" != "$version" ]; then
        echo "dev/avinlang/fettle/version/version.avin gives \`val version\` \`$have\`, not $version: change it there"
        echo "(avin.hocon is right), commit, and run this again"
        return 1
    fi
    echo "dev/avinlang/fettle/version/version.avin gives val version $version"
}

build() {
    mkdir -p "$stage/$name" || return 1
    (cd "$repo" && "$avin" build . -o "$bin")
}

check_executable() {
    first=$("$bin" --version)
    if [ "$first" != "fettle $version" ]; then
        echo "the staged executable says \`$first\`, not \`fettle $version\`: \`val version\` in"
        echo "dev/avinlang/fettle/version/version.avin is not avin.hocon's"
        return 1
    fi
    echo "the staged executable says: $first"
}

# Every library the executable links lives under /usr/lib/: nothing from Homebrew.
check_libraries() {
    "$otool" -L "$bin" > "$work/otool" || return 1
    cat "$work/otool"
    # The first line names the file; each later line is "<path> (compatibility version …)".
    others=$(sed 1d "$work/otool" | sed 's/^[[:space:]]*//; s/ (.*//' | grep -v '^/usr/lib/')
    if [ -n "$others" ]; then
        echo "the executable links libraries outside /usr/lib/:"
        echo "$others"
        return 1
    fi
    echo "the executable links only libraries under /usr/lib/"
}

check_example() {
    (cd "$repo" && "$bin" check examples/ubuntu-vps)
}

# The staging directory holds fettle and nothing else, so a build's side files never ship.
check_staged() {
    (cd "$stage" && find . | sed 's|^\./||' | LC_ALL=C sort) > "$work/staged" || return 1
    printf '.\n%s\n%s/fettle\n' "$name" "$name" | LC_ALL=C sort > "$work/expected"
    if ! diff "$work/expected" "$work/staged"; then
        echo "the staging directory does not hold exactly $name/fettle"
        return 1
    fi
    echo "the staging directory holds exactly $name/fettle"
}

package() {
    rm -f "$tarball"
    COPYFILE_DISABLE=1 tar -czf "$tarball" -C "$stage" "$name" || return 1
    tar -tzf "$tarball" | sed 's|/$||' | LC_ALL=C sort > "$work/packed" || return 1
    printf '%s\n%s\n' "$name" "$name/fettle" | LC_ALL=C sort > "$work/expected"
    if ! diff "$work/expected" "$work/packed"; then
        echo "$asset does not hold exactly $name/ and $name/fettle"
        return 1
    fi
    echo "$asset holds exactly $name/fettle"
}

step 01-tree check_tree
step 02-version check_version
step 03-build build
step 04-executable check_executable
step 05-libraries check_libraries
step 06-example check_example
step 07-staged check_staged
step 08-package package

sha=$(shasum -a 256 "$tarball" | sed 's/ .*//')
[ -n "$sha" ] || { echo "release.sh: cannot hash $tarball"; exit 1; }
cat <<EOF
tarball: $tarball
sha256: $sha

Nothing is tagged, released or changed in the formula. What comes next, by hand:

  gh release create v$version "$tarball" --repo fettleops/fettle --target $(git -C "$repo" rev-parse HEAD) --title "fettle $version" --notes-file <notes>

in /Users/ed/dev/fettleops/homebrew-tap/Formula/fettle.rb, these two lines, then committed and pushed:

  version "$version"
  sha256 "$sha"

  sudo -n -u work -H /opt/homebrew/bin/brew update
  sudo -n -u work -H /opt/homebrew/bin/brew upgrade fettle
  sudo -n -u work -H /opt/homebrew/bin/brew test fettle
  fettle --version
EOF
