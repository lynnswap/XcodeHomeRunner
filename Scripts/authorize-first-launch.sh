#!/bin/sh
# The runner can write to /Applications. Verify the private copy after sudo authenticates.
set -eu
[ "$#" -eq 2 ] || { echo "Expected an Xcode app name and build." >&2; exit 1; }
name=$(/usr/bin/printf '%s' "$1" | /usr/bin/base64 -D)
case "$name" in
    */*) echo "Expected an app name in /Applications." >&2; exit 1 ;;
    *.app) ;;
    *) echo "Expected an Xcode app bundle." >&2; exit 1 ;;
esac
source_app="/Applications/$name"
expected_build=$(/usr/bin/printf '%s' "$2" | /usr/bin/base64 -D)
umask 077
stage=$(/usr/bin/mktemp -d /private/tmp/XcodeFirstLaunch.XXXXXXXX)
trap 'status=$?; /bin/rm -rf "$stage" || exit 1; exit "$status"' EXIT
trap 'exit 1' HUP INT TERM
cd "$stage"
copy="$stage/Xcode.app"
/bin/cp -cRP "$source_app" "$copy"
if [ -L "$copy" ] || [ -L "$copy/Contents" ]; then
    echo "The private copy must contain the Xcode bundle." >&2
    exit 1
fi
/usr/bin/codesign --verify --deep --strict -R='anchor apple and identifier "com.apple.dt.Xcode"' "$copy"
build=$(/usr/bin/plutil -extract ProductBuildVersion raw "$copy/Contents/version.plist")
if [ "$build" != "$expected_build" ]; then
    echo "The private Xcode copy contains build $build. Expected $expected_build." >&2
    exit 1
fi
developer="$copy/Contents/Developer"
/usr/bin/env -i HOME="$HOME" PATH=/usr/bin:/bin:/usr/sbin:/sbin DEVELOPER_DIR="$developer" \
    "$developer/usr/bin/xcodebuild" -runFirstLaunch
