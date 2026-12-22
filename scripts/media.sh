#!/bin/bash
set -euo pipefail

# The adapter is loaded by its CLI, never linked into the launcher.
revision=ca788dc4375c50433e64c7891a8002eda2018a3d
digest=bccf5d8b06592c55385f804e9a55b36d45feffdc801f7e4733f40a9e571d3e26
cd "$1"
archive="mediaremote-adapter-$revision.tar.gz"
if [[ ! -f "$archive" ]]; then
    curl -fsSL --retry 2 --max-time 45 "https://codeload.github.com/ungive/mediaremote-adapter/tar.gz/$revision" -o "$archive.part"
    echo "$digest  $archive.part" | shasum -a 256 -c -
    mv "$archive.part" "$archive"
fi
echo "$digest  $archive" | shasum -a 256 -c -
src=$(mktemp -d "$PWD/media.XXXXXXXX")
trap 'rm -rf "$src"' EXIT
tar -xzf "$archive" --strip-components 1 -C "$src"
name=MediaRemoteAdapter
framework="$PWD/$name.framework"
version="$framework/Versions/A"
mkdir -p "$version/Resources"
ln -sfn A "$framework/Versions/Current"
ln -sfn Versions/Current/Resources "$framework/Resources"
ln -sfn "Versions/Current/$name" "$framework/$name"
info="$version/Resources/Info.plist"
plutil -create xml1 "$info"
plutil -insert CFBundleIdentifier -string "com.vandenbe.$name" "$info"
plutil -insert CFBundleExecutable -string "$name" "$info"
plutil -insert CFBundlePackageType -string FMWK "$info"
plutil -insert CFBundleVersion -string 1 "$info"
cp "$src/LICENSE" "$version/Resources/LICENSE"
cp "$src/bin/mediaremote-adapter.pl" .
xcrun clang -O2 -fobjc-arc -dynamiclib -I"$src/include" -I"$src/src" \
    "$src"/src/{adapter,private,utility}/*.m -framework Foundation -framework AppKit -framework UniformTypeIdentifiers \
    -install_name "@rpath/$name.framework/Versions/A/$name" -o "$version/$name"
