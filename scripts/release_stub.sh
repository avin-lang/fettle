#!/bin/sh
# A stand-in for the avin compiler and for otool, used only by release_test.sh to drive
# scripts/release.sh.
# `build . -o OUT` writes, as OUT, a script whose `--version` prints `fettle $STUB_VERSION` and whose
# `check DIR` succeeds; any other build is refused. `-L FILE` lists libraries as otool does.
# $STUB_MODE says what else happens: `extra` leaves a second file beside OUT, `fail` exits 4 having
# written nothing, `dylib` makes -L list a library outside /usr/lib/, `badcheck` makes the built
# executable's `check` fail with status 3.
if [ "$1" = -L ]; then
    printf '%s:\n\t/usr/lib/libSystem.B.dylib (compatibility version 1.0.0, current version 1.0.0)\n' "$2"
    printf '\t/usr/lib/libc++.1.dylib (compatibility version 1.0.0, current version 1.0.0)\n'
    if [ "$STUB_MODE" = dylib ]; then
        printf '\t/opt/homebrew/lib/libssh.4.dylib (compatibility version 1.0.0, current version 1.0.0)\n'
    fi
    exit 0
fi
if [ "$1" != build ] || [ "$2" != . ] || [ "$3" != -o ] || [ -z "$4" ]; then
    echo "stub: not the release build: $*" >&2
    exit 5
fi
case "$STUB_MODE" in
fail)
    echo "stub: the build failed"
    exit 4
    ;;
extra)
    printf 'left by the build\n' > "$(dirname "$4")/fettle.dSYM"
    ;;
esac
check=0
[ "$STUB_MODE" = badcheck ] && check=3
cat > "$4" <<EOF
#!/bin/sh
if [ "\$1" = --version ]; then
    echo "fettle $STUB_VERSION"
elif [ "\$1" = check ]; then
    [ -d "\$2" ] || { echo "no such project: \$2"; exit 1; }
    [ $check = 0 ] && echo "ok" || echo "check: the project does not check"
    exit $check
fi
EOF
chmod +x "$4"
