#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
build="$HOME/Library/Caches/Lumen/build"
export CARGO_TARGET_DIR="$build/cargo"
export MACOSX_DEPLOYMENT_TARGET=14.0
export CGO_ENABLED=1
export CGO_CFLAGS="${CGO_CFLAGS:--O2 -g} -mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET"
case ${1:-} in
    test) testing=1; shift ;;
    "") testing=0 ;;
    *) echo "Usage: ./build.sh [test [--debug] [group ...]]" >&2; exit 2 ;;
esac
cargo build --manifest-path core/Cargo.toml --release --locked --lib --bin LumenOCR
[[ -x "$CARGO_TARGET_DIR/release/LumenOCR" ]] || { echo "Missing LumenOCR executable" >&2; exit 1; }
cp "$CARGO_TARGET_DIR/release/LumenOCR" "$build/LumenOCR"
(cd onepassword && go build -mod=readonly -trimpath -ldflags='-s -w' -o "$build/Lumen1Password" .)
bash scripts/paddleocr.sh "$build"
swiftflags=(-swift-version 6 -target "$(uname -m)-apple-macosx$MACOSX_DEPLOYMENT_TARGET" -import-objc-header macos/Lumen.h
    -L "$CARGO_TARGET_DIR/release" -llumen -framework CoreServices)
roots=(macos)
if [[ $testing == 1 ]]; then roots+=(tests); fi
sources=()
while IFS= read -r -d '' source; do
    if [[ $testing == 1 && $source == macos/App/Lumen.swift ]]; then continue; fi
    sources+=("$source")
done < <(find "${roots[@]}" -type f -name '*.swift' -print0 | LC_ALL=C sort -z)
if [[ $testing == 1 ]]; then
    debug=0
    failed=()
    if [[ ${1:-} == --debug ]]; then debug=1; shift; fi
    if [[ $# == 0 ]]; then
        cargo test --manifest-path core/Cargo.toml --locked || failed+=(Rust)
        (cd onepassword && go test -mod=readonly ./...) || failed+=(Go)
        bash steam/build.sh "$build" test || failed+=(Steam)
        bash scene/build.sh "$build" test || failed+=(Scene)
        bash saver/build.sh "$build" test || failed+=(Saver)
    fi
    if [[ $debug == 1 ]]; then
        objects="$build/debug"
        mkdir -p "$objects"
        (cd "$objects" && mkdir -p "${sources[@]%/*}")
        map="$objects/outputs.json"
        {
            printf '{"":{"swift-dependencies":"%s/main.swiftdeps"}' "$objects"
            for file in "${sources[@]}"; do
                path="$objects/$file"
                printf ',"%s":{"object":"%s.o","swift-dependencies":"%s.swiftdeps","dependencies":"%s.d"}' "$file" "$path" "$path" "$path"
            done
            echo '}'
        } > "$map"
        swiftflags+=(-Onone -g -pch-output-dir "$objects" -incremental -emit-dependencies -output-file-map "$map")
    fi
    xcrun swiftc "${swiftflags[@]}" "${sources[@]}" -o "$build/tests"
    if [[ $# == 0 ]]; then
        suites=$("$build/tests" --list)
        [[ -n "$suites" ]] || { echo "No test suites found" >&2; exit 1; }
        read -r -a all_suites <<< "$suites"
        set -- "${all_suites[@]}"
    fi
    for suite in "$@"; do
        echo "== Swift: $suite =="
        "$build/tests" "$suite" || failed+=("$suite")
    done
    if (( ${#failed[@]} )); then echo "Failed: ${failed[*]}" >&2; exit 1; fi
    exit 0
fi
bash scripts/media.sh "$build"
bash steam/build.sh "$build"
bash scene/build.sh "$build"
bash video/build.sh "$build"
bash saver/build.sh "$build"
xcrun swiftc "${swiftflags[@]}" -Osize -whole-module-optimization -Xlinker -dead_strip "${sources[@]}" -o "$build/Lumen"
xcrun strip -x "$build/Lumen"
xcrun swiftc -swift-version 6 macos/App/LumenMark.swift scripts/Icon.swift -o "$build/Icon"
"$build/Icon" "$build/Lumen.iconset"
iconutil -c icns "$build/Lumen.iconset" -o "$build/Lumen.icns"
xcrun swift -swift-version 6 scripts/Install.swift "$build"
codesign --verify --strict --verbose=2 /Applications/Lumen.app
open -g /Applications/Lumen.app --args --background
