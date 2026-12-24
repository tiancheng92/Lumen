#!/bin/bash
set -euo pipefail
umask 077

target=${1:?Missing signing target}
name="Lumen Local Code Signing"
keychain="$HOME/Library/Keychains/login.keychain-db"

identity() {
    security find-identity -p codesigning "$keychain" |
        awk -F '"' -v name="$name" '$2 == name {split($1, fields, " "); print fields[2]}'
}

hash=$(identity)
if [[ -z "$hash" ]]; then
    tmp=$(mktemp -d)
    cleanup() {
        for file in "$tmp/key.pem" "$tmp/cert.pem" "$tmp/identity.pem"; do
            if [[ -f "$file" ]]; then unlink "$file"; fi
        done
        rmdir "$tmp"
    }
    trap cleanup EXIT
    /usr/bin/openssl req -x509 -newkey rsa:2048 -sha256 -nodes -days 3650 \
        -subj "/CN=$name" -addext basicConstraints=critical,CA:FALSE \
        -addext keyUsage=critical,digitalSignature -addext extendedKeyUsage=critical,codeSigning \
        -keyout "$tmp/key.pem" -out "$tmp/cert.pem"
    cat "$tmp/key.pem" "$tmp/cert.pem" > "$tmp/identity.pem"
    security import "$tmp/identity.pem" -f pemseq -x -T /usr/bin/codesign -k "$keychain"
    hash=$(identity)
fi
[[ "$hash" =~ ^[0-9A-Fa-f]{40}$ ]] || { echo "Expected one $name identity." >&2; exit 1; }
media="$target/Contents/Frameworks/MediaRemoteAdapter.framework"
codesign --force --sign "$hash" --options runtime --timestamp=none "$media"
codesign --verify --strict --verbose=2 -R="identifier \"com.vandenbe.MediaRemoteAdapter\" and certificate leaf = H\"$hash\"" "$media"
runtime="$target/Contents/Frameworks/libonnxruntime.dylib"
codesign --force --sign "$hash" --identifier local.lumen.launcher.onnxruntime --options runtime --timestamp=none "$runtime"
codesign --verify --strict --verbose=2 -R="identifier \"local.lumen.launcher.onnxruntime\" and certificate leaf = H\"$hash\"" "$runtime"
# Only the helpers load third-party libraries without a matching Team ID.
sign_helper() {
    local helper="$target/Contents/Helpers/$1" identifier="$2"
    codesign --force --sign "$hash" --identifier "$identifier" --timestamp=none "$helper"
    codesign --verify --strict --verbose=2 -R="identifier \"$identifier\" and certificate leaf = H\"$hash\"" "$helper"
}
sign_helper Lumen1Password local.lumen.launcher.1password
sign_helper LumenOCR local.lumen.launcher.ocr
codesign --force --sign "$hash" --options runtime --entitlements macos/Lumen.entitlements --timestamp=none "$target"
codesign --verify --deep --strict --verbose=2 \
    -R='entitlement ["com.apple.security.personal-information.calendars"] exists and entitlement ["com.apple.security.automation.apple-events"] exists and entitlement ["com.apple.security.device.audio-input"] exists' "$target"
