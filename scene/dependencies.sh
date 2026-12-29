# Sourced by the renderer's dependency builds. All downloads are pinned and staged outside the checkout.
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
rig=${1:?Missing scene cache}
export MACOSX_DEPLOYMENT_TARGET=14.2
export PATH="$rig/tools/cmake/data/bin:$rig/tools/bin:$PATH"
jobs=${JOBS:-10}
mkdir -p "$rig/src" "$rig/deps/lib" "$rig/deps/licenses"
stage=$(mktemp -d "$rig/dependencies.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT

extract() {
    local path="$1" url="$2" digest="$3" archive="$rig/src/$1.tar.gz"
    if [[ ! -f "$archive" ]] || ! echo "$digest  $archive" | shasum -a 256 --status -c -; then
        curl -fsSL --proto '=https' --retry 2 --connect-timeout 20 --max-time 300 \
            "https://codeload.github.com/$url" -o "$stage/source"
        echo "$digest  $stage/source" | shasum -a 256 -c -
        mv "$stage/source" "$archive"
    fi
    if [[ ! -d "$sources/$path" ]]; then
        mkdir "$stage/source"
        tar -xzf "$archive" --strip-components=1 -C "$stage/source"
        mv "$stage/source" "$sources/$path"
    fi
}
