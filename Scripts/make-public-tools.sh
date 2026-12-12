#!/bin/bash
set -euo pipefail
umask 077
xcode=$1
image=$2
stage=$(mktemp -d)
trap 'rmdir "$stage"' EXIT
diskutil image create blank --format ASIF --size 40G --volumeName XHRTrustedTools "$image"
diskutil image attach --nobrowse --mountPoint "$stage/Tools" "$image"
trap 'diskutil eject "$stage/Tools" && rmdir "$stage"' EXIT
ditto --norsrc --noextattr --noacl "$xcode" "$stage/Tools/Xcode.app"
codesign --verify --strict "$stage/Tools/Xcode.app"
