#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
rig="${1:?Missing build cache}/scene"
src="$root/scene/VideoRenderer/Sources/VideoRenderer"
xcrun clang++ -std=c++20 -fobjc-arc -O2 -mmacosx-version-min=14.2 -Wno-deprecated-declarations \
    -I"$src" -I"$rig/deps/include" -L"$rig/deps/lib" "$src/VRTranscoder.mm" "$root/video/main.mm" \
    -lavformat -lavcodec -lavutil -lswscale -lswresample -framework AVFoundation -framework Foundation \
    -framework CoreMedia -framework CoreVideo -framework CoreGraphics -framework AudioToolbox -Wl,-no_adhoc_codesign \
    -Wl,-rpath,@executable_path/../Frameworks -o "$rig/out/Helpers/LumenVideo"
