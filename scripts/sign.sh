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
sign_component() {
    local file="$1" identifier="$2"
    shift 2
    codesign --force --sign "$hash" --identifier "$identifier" --timestamp=none "$@" "$file"
    codesign --verify --strict --verbose=2 -R="identifier \"$identifier\" and certificate leaf = H\"$hash\"" "$file"
}
sign_renderer_libraries() {
    local lib
    for lib in "$1"/Frameworks/*.dylib; do
        case "${lib##*/}" in
            libonnxruntime.dylib) continue ;;
            libLumenSceneEngine.dylib) sign_component "$lib" local.lumen.launcher.scene.engine ;;
            *) sign_component "$lib" "local.lumen.launcher.scene.${lib##*/}" ;;
        esac
    done
}
if [[ ${2:-} == scene-check ]]; then
    sign_renderer_libraries "$target"
    for helper in "$target"/Helpers/*; do
        sign_component "$helper" "local.lumen.launcher.tests.${helper##*/}"
    done
    exit 0
fi
media="$target/Contents/Frameworks/MediaRemoteAdapter.framework"
codesign --force --sign "$hash" --options runtime --timestamp=none "$media"
codesign --verify --strict --verbose=2 -R="identifier \"com.vandenbe.MediaRemoteAdapter\" and certificate leaf = H\"$hash\"" "$media"
sign_component "$target/Contents/Frameworks/libonnxruntime.dylib" local.lumen.launcher.onnxruntime --options runtime
helpers="$target/Contents/Helpers"
sign_component "$target/Contents/Resources/Lumen.saver" local.lumen.launcher.saver
sign_component "$helpers/Lumen1Password" local.lumen.launcher.1password
sign_component "$helpers/LumenOCR" local.lumen.launcher.ocr
if [[ -f "$helpers/LumenScene" ]]; then
    sign_renderer_libraries "$target/Contents"
    sign_component "$helpers/LumenScene" local.lumen.launcher.scene
    sign_component "$helpers/LumenVideo" local.lumen.launcher.video
    sign_component "$helpers/LumenSceneBaker" local.lumen.launcher.scene.baker
    sign_component "$helpers/LumenWebBaker" local.lumen.launcher.web.baker
    sign_component "$helpers/LumenVideoBaker" local.lumen.launcher.video.baker
fi
sign_component "$helpers/LumenSteam" local.lumen.launcher.steam --options runtime --entitlements steam/LumenSteam.entitlements
DOTNET_EnableDiagnostics=0 "$target/Contents/Helpers/LumenSteam" --self-check
codesign --force --sign "$hash" --options runtime --entitlements macos/Lumen.entitlements --timestamp=none "$target"
codesign --verify --deep --strict --verbose=2 \
    -R='entitlement ["com.apple.security.personal-information.calendars"] exists and entitlement ["com.apple.security.automation.apple-events"] exists and entitlement ["com.apple.security.device.audio-input"] exists' "$target"
