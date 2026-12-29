#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")" && pwd)
build=${1:?Missing build cache}
mode=${2:-release}
RIG="$build/scene"
export MACOSX_DEPLOYMENT_TARGET=14.2
export CARGO_TARGET_DIR="$build/cargo"
mkdir -p "$RIG"
cd "$RIG"
work=$(mktemp -d "$RIG/stage.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
llvm=$(brew --prefix llvm)
test -x "$llvm/bin/clang-scan-deps"
command -v pkg-config >/dev/null
if [[ ! -x tools/cmake/data/bin/cmake || ! -x tools/bin/ninja ]]; then
    cat > tool-wheels.txt <<'EOF'
cmake==4.5.1 --hash=sha256:0186dbbe478778bf84be5285ae3ed7efdf16cd7956aa10b150b52d3d3846c853
ninja==1.13.2 --hash=sha256:fd82e26c0706ad4ab88e5fdd26f3fab0a987a90f810160f6c322e752c6af298b
EOF
    python3 -m pip --isolated install --disable-pip-version-check --index-url https://pypi.org/simple --cache-dir "$RIG/pipcache" --require-hashes --only-binary=:all: --no-deps --target "$RIG/tools" -r tool-wheels.txt
fi
export PATH="$RIG/tools/cmake/data/bin:$RIG/tools/bin:$PATH"
cargo build --release --locked --manifest-path "$root/rust/Cargo.toml"
if [[ $mode == test ]]; then cargo test --locked --manifest-path "$root/rust/Cargo.toml"; fi
bash "$root/vulkan.sh" "$RIG"
bash "$root/media.sh" "$RIG"
sdk="$RIG/deps"
export PKG_CONFIG_LIBDIR="$sdk/lib/pkgconfig" PKG_CONFIG_PATH="$sdk/lib/pkgconfig"
jobs=${JOBS:-10}
sourceDir="$root/SceneRenderer"
cmake -S "$sourceDir/Vendor/glslang" -B "$RIG/local-glslang" -G Ninja -DCMAKE_BUILD_TYPE=Release \
    -DENABLE_OPT=0 -DGLSLANG_TESTS=0 -DENABLE_GLSLANG_BINARIES=ON
cmake --build "$RIG/local-glslang" --target glslang-standalone --parallel "$jobs"
export PATH="$RIG/local-glslang/StandAlone:$PATH"
cxx="-nostdinc++ -isystem $(xcrun --sdk macosx --show-sdk-path)/usr/include/c++/v1"
config=(-G Ninja -DCMAKE_PREFIX_PATH="$sdk" -DPKG_CONFIG_USE_CMAKE_PREFIX_PATH=OFF -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_DEPLOYMENT_TARGET="$MACOSX_DEPLOYMENT_TARGET"
    -DCMAKE_EXE_LINKER_FLAGS=-Wl,-no_adhoc_codesign -DCMAKE_SHARED_LINKER_FLAGS=-Wl,-no_adhoc_codesign
    -DCMAKE_BUILD_WITH_INSTALL_RPATH=ON '-DCMAKE_INSTALL_RPATH=@executable_path/../Frameworks')
cmake -S "$sourceDir" -B "$RIG/local" "${config[@]}" -DCMAKE_C_COMPILER="$llvm/bin/clang" \
    -DCMAKE_CXX_COMPILER="$llvm/bin/clang++" -DCMAKE_CXX_FLAGS="$cxx" -DCMAKE_OBJCXX_FLAGS="$cxx" \
    -DLUMEN_SPIRV="$RIG/graphics" -DLUMEN_SCENE_RUST="$CARGO_TARGET_DIR/release/liblumen_scene.a" -DSCENERENDERER_BUILD_VIEWER=OFF -DSCENERENDERER_BUILD_TESTS=ON \
    -DVulkan_INCLUDE_DIR="$RIG/graphics/src/Vulkan-Headers/include" -DVulkan_LIBRARY="$sdk/lib/libvulkan.1.dylib" \
    -DFREETYPE_INCLUDE_DIR_ft2build="$sdk/include/freetype2" -DFREETYPE_INCLUDE_DIR_freetype2="$sdk/include/freetype2" \
    -DFREETYPE_LIBRARY="$sdk/lib/libfreetype.dylib"
tests=(SceneRendererPuppetAlphaTests SceneRendererScriptCompatibilityTests SceneRendererPerformanceTests
       SceneRendererRuntimeCompatibilityTests SceneRendererLayerVisibilityTests SceneRendererTextGeometryTests
       SceneRendererWallpaperPositionTests)
targets=(SceneWallpaper SceneBaker)
if [[ $mode == test ]]; then targets+=("${tests[@]}"); fi
cmake --build "$RIG/local" --target "${targets[@]}" --parallel "$jobs"
for type in Video Web; do
    cmake -S "$root/${type}Renderer" -B "$RIG/local-$type" "${config[@]}"
    cmake --build "$RIG/local-$type" --target "${type}Baker" --parallel "$jobs"
done

out="$work/out"
mkdir -p "$out/Frameworks" "$out/Helpers" "$out/Scene/vulkan/icd.d"
for name in avcodec avformat avutil swscale swresample dav1d freetype fontconfig lz4 png16 brotlidec brotlicommon MoltenVK vulkan.1; do
    lib="$sdk/lib/lib$name.dylib"
    id=$(otool -D "$lib" | tail -1)
    [[ $id == @rpath/lib*.dylib ]]
    cp -L "$lib" "$out/Frameworks/${id##*/}"
done
cp "$RIG/local/Tools/SceneScreenSaver/libLumenSceneEngine.dylib" "$out/Frameworks/"
cp "$RIG/local/Tools/SceneWallpaper/SceneWallpaper" "$out/Helpers/LumenScene"
cp "$RIG/local/Tools/SceneBaker/SceneBaker" "$out/Helpers/LumenSceneBaker"
for type in Video Web; do
    cp "$RIG/local-$type/Tools/${type}Baker/${type}Baker" "$out/Helpers/Lumen${type}Baker"
done
for file in "$out"/Frameworks/* "$out"/Helpers/*; do
    while read -r dep _; do
        case "$dep" in
            /System/Library/*|/usr/lib/*) ;;
            @rpath/*) test -f "$out/Frameworks/${dep#@rpath/}" ;;
            *) echo "Unexpected renderer dependency: $dep" >&2; exit 1 ;;
        esac
    done < <(otool -L "$file" | tail -n +2)
done
cp "$root/MoltenVK_icd.json" "$out/Scene/vulkan/icd.d/"
if [[ $mode == test ]]; then
    for name in "${tests[@]}"; do cp "$RIG/local/$name" "$out/Helpers/"; done
    # Use the installed ICD's path relative to Frameworks, with the uncompressed test fixtures.
    mkdir "$out/Resources"
    mv "$out/Scene" "$out/Resources/"
    cd "$root/.."
    bash scripts/sign.sh "$out" scene-check
    export TMPDIR="$work" HOME="$work" SCENERENDERER_ASSETS_DIR="$root/assets" FONTCONFIG_FILE="$root/fonts.conf"
    export VK_DRIVER_FILES="$out/Resources/Scene/vulkan/icd.d/MoltenVK_icd.json"
    for name in "${tests[@]}"; do "$out/Helpers/$name"; done
    exit 0
fi
cp "$root/WebRenderer/Sources/WebRenderer/WRLive2DCompatibility.js" "$root/fonts.conf" "$out/Scene/"
cp -R "$sdk/licenses" "$out/Scene/Licenses"
mkdir -p "$out/Scene/assets"
cp -R "$root/assets/zcompat" "$out/Scene/assets/"
"$CARGO_TARGET_DIR/release/lumen-pack" "$root/assets" "$out/Scene/assets/assets.mpak"
COPYFILE_DISABLE=1 tar -czf "$out/Scene/LumenScene-source.tar.gz" -C "$root/.." scene video
if [[ -d "$RIG/out" ]]; then mv "$RIG/out" "$work/old"; fi
mv "$out" "$RIG/out"
