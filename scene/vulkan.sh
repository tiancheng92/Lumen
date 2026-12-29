#!/bin/bash
source "$(dirname "$0")/dependencies.sh"
dir="$rig/graphics"
sources="$dir/src"
mkdir -p "$sources" "$rig/deps/licenses/Vulkan"
cross=6c09849fe88c48eaed08413aa022aaa136a3a057
extract SPIRV-Cross "KhronosGroup/SPIRV-Cross/tar.gz/$cross" b81b9956289950570953738e666a031ca32ff64e4fc925eba89f227c42109518
extract cereal USCiLab/cereal/tar.gz/a56bad8bbb770ee266e930c95d37fff2a5be7fea 12e10fb541270632f6683286ce8c7e8c321fe4addb53fa91ed498b95c1758f93
extract Vulkan-Headers KhronosGroup/Vulkan-Headers/tar.gz/refs/tags/v1.4.363 cbaf687d3c59b9666fe080e7f8396b6b4f4d344a768ee6b337c59852f4526b68
extract Vulkan-Loader KhronosGroup/Vulkan-Loader/tar.gz/refs/tags/v1.4.363 cc520304a4d8de9a6a1699553d6090aef0c25f87ef6cbc16b7c84ebd99093264
config=(-G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_DEPLOYMENT_TARGET="$MACOSX_DEPLOYMENT_TARGET"
    -DCMAKE_SHARED_LINKER_FLAGS=-Wl,-no_adhoc_codesign)
cmake -S "$sources/Vulkan-Headers" -B "$dir/headers" "${config[@]}" -DCMAKE_INSTALL_PREFIX="$dir/sdk" -DVULKAN_HEADERS_ENABLE_TESTS=OFF
cmake --install "$dir/headers" >/dev/null
cmake -S "$sources/Vulkan-Loader" -B "$dir/loader" "${config[@]}" -DCMAKE_PREFIX_PATH="$dir/sdk" -DBUILD_TESTS=OFF
cmake --build "$dir/loader" --target vulkan --parallel "$jobs"
cmake -S "$root/vulkan" -B "$dir/mvk" "${config[@]}" -DDEPS="$sources" -DCROSS_REVISION="$cross"
cmake --build "$dir/mvk" --parallel "$jobs"
cp -L "$dir/loader/loader/libvulkan.1.dylib" "$dir/mvk/libMoltenVK.dylib" "$rig/deps/lib/"
cp "$root/vulkan/LICENSE" "$rig/deps/licenses/Vulkan/MoltenVK.txt"
for name in SPIRV-Cross cereal Vulkan-Headers Vulkan-Loader; do
    path="$rig/deps/licenses/Vulkan/$name"
    mkdir -p "$path"
    cp -R "$sources/$name"/LICENSE* "$path/"
done
