#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")" && pwd)
build=${1:?Missing build cache}
stage=$(mktemp -d "$build/saver.XXXXXXXX")
trap 'rm -r "$stage"' EXIT
bundle="$stage/Lumen.saver"
mkdir -p "$bundle/Contents/MacOS"
cp "$root/Info.plist" "$bundle/Contents/"
flags=(-swift-version 6 -target "$(uname -m)-apple-macosx14.0" -O -parse-as-library -Xlinker -no_adhoc_codesign)
if [[ ${2:-} == test ]]; then flags+=(-D SAVER_TEST); fi
xcrun swiftc "${flags[@]}" -Xlinker -bundle "$root/LumenSaverView.swift" -o "$bundle/Contents/MacOS/LumenSaver"
if [[ ${2:-} == test ]]; then
    xcrun swiftc "${flags[@]}" "$root/Tests.swift" -o "$stage/Tests"
    hash=$(security find-identity -p codesigning "$HOME/Library/Keychains/login.keychain-db" |
        awk -F '"' '$2 == "Lumen Local Code Signing" {split($1, fields, " "); print fields[2]}')
    [[ "$hash" =~ ^[0-9A-Fa-f]{40}$ ]]
    codesign --sign "$hash" --timestamp=none "$bundle"
    codesign --sign "$hash" --timestamp=none --identifier local.lumen.launcher.tests.saver "$stage/Tests"
    codesign --verify --strict -R="identifier \"local.lumen.launcher.saver\" and certificate leaf = H\"$hash\"" "$bundle"
    "$stage/Tests" "$bundle" Idle.mp4
    mv "$bundle" "$stage/LumenLock.saver"
    "$stage/Tests" "$stage/LumenLock.saver" Lock.mp4
else
    if [[ -d "$build/Lumen.saver" ]]; then mv "$build/Lumen.saver" "$stage/old"; fi
    mv "$bundle" "$build/"
fi
