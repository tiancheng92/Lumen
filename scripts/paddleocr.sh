#!/bin/bash
set -euo pipefail

# Keep the model and runtime beside the test executable. Only verified files
# are copied into the app, and the staged runtime is signed with Lumen's key.
cd "${1:?Missing build cache directory}"
mkdir -p PaddleOCR
work=$(mktemp -d "$PWD/paddleocr.XXXXXXXX")
cleanup() {
    for file in "$work"/*; do
        if [[ -f "$file" ]]; then unlink "$file"; fi
    done
    rmdir "$work"
}
trap cleanup EXIT

matches() {
    [[ -f "$1" && ! -L "$1" ]] && printf '%s  %s\n' "$2" "$1" | shasum -a 256 --status -c -
}

fetch() {
    if matches "$1" "$2"; then return; fi
    echo "Preparing ${1##*/}…"
    curl -fsSL --proto '=https' --retry 2 --connect-timeout 20 --max-time 600 "$3" -o "$work/download"
    matches "$work/download" "$2" || { echo "SHA-256 mismatch for $1" >&2; exit 1; }
    mv "$work/download" "$1"
}

revision=50c7eacafc52fa7bcf4194e8cd08e46f8558504b
paddle=5cf92330404ea5860077b488557bdce2268e980e
fetch PaddleOCR/rec.onnx 9c09abf0957f7968c7586464b7397b84ad2387a0497a351af40e9acc71b673ba \
    "https://huggingface.co/PaddlePaddle/PP-OCRv6_medium_rec_onnx/resolve/$revision/inference.onnx"
# Byte-identical to the 18,708 entries in the model's PostProcess.character_dict.
fetch PaddleOCR/dict.txt b5f2bfe2bdd9448429e3e82b51c789775d9b42f2403d082b00662eb77e401c5d \
    "https://raw.githubusercontent.com/PaddlePaddle/PaddleOCR/$paddle/ppocr/utils/dict/ppocrv6_dict.txt"
fetch PaddleOCR/PaddleOCR-LICENSE 3840c5c0c61c294264d2dd77b8777be6ddd90121ef4e0e64abcd22edea581d6e \
    "https://raw.githubusercontent.com/PaddlePaddle/PaddleOCR/$paddle/LICENSE"

# Microsoft's wheels are ZIP archives. Use only the native C runtime and its notices.
case "$(uname -m)" in
    arm64)
        version=1.32.0
        wheel=6f/a4/480cd367bc135dd9951c89d461cc6af6be9302cd2ce91e231f6cb0e7ee1b/onnxruntime-1.32.0-cp312-cp312-macosx_14_0_arm64.whl
        archive=d52510bbbcc880c13b826f7d75cdf33ac5cf0bb864d960000fc29ce73f0cb83e
        library=fa585fabbea65b823b9a8f7e27d46aee3989d1be7e36b528203d3a1fd613aae7
        notices=d8696258afcf9df7827a5e01d6b6d55ee9b461b4e82020f5f48242deb9cc2270
        ;;
    x86_64)
        # Intel builds are available through 1.23.2. Rust targets the matching C API.
        version=1.23.2
        wheel=91/9d/a81aafd899b900101988ead7fb14974c8a58695338ab6a0f3d6b0100f30b/onnxruntime-1.23.2-cp312-cp312-macosx_13_0_x86_64.whl
        archive=218295a8acae83905f6f1aed8cacb8e3eb3bd7513a13fe4ba3b2664a19fc4a6b
        library=41e7960eccef34f60ca21d091d37bc97d0e70a0b4ce902babf5f795a76e1af74
        notices=e9e90971a8e75a9a8ac0c6412e29c1202d079998389915aa485f46c816c3b4cc
        ;;
    *) echo "Unsupported macOS architecture: $(uname -m)" >&2; exit 1 ;;
esac
license=2f07c72751aed99790b8a4869cf2311df85a860b22ded05fa22803587a48922c
if ! matches libonnxruntime.dylib "$library" || ! matches PaddleOCR/ONNXRuntime-LICENSE "$license" ||
   ! matches PaddleOCR/ONNXRuntime-ThirdPartyNotices.txt "$notices"; then
    fetch "$work/runtime.whl" "$archive" "https://files.pythonhosted.org/packages/$wheel"
    unzip -p "$work/runtime.whl" "onnxruntime/capi/libonnxruntime.$version.dylib" > "$work/libonnxruntime.dylib"
    unzip -p "$work/runtime.whl" onnxruntime/LICENSE > "$work/LICENSE"
    unzip -p "$work/runtime.whl" onnxruntime/ThirdPartyNotices.txt > "$work/ThirdPartyNotices.txt"
    matches "$work/libonnxruntime.dylib" "$library" && matches "$work/LICENSE" "$license" &&
        matches "$work/ThirdPartyNotices.txt" "$notices" || { echo "Invalid ONNX Runtime archive" >&2; exit 1; }
    chmod 755 "$work/libonnxruntime.dylib"
    mv "$work/libonnxruntime.dylib" libonnxruntime.dylib
    mv "$work/LICENSE" PaddleOCR/ONNXRuntime-LICENSE
    mv "$work/ThirdPartyNotices.txt" PaddleOCR/ONNXRuntime-ThirdPartyNotices.txt
fi

cat > "$work/Sources.txt" <<EOF
PP-OCRv6_medium_rec ONNX and dictionary, PaddlePaddle Authors (Apache-2.0)
https://huggingface.co/PaddlePaddle/PP-OCRv6_medium_rec_onnx/tree/$revision
https://github.com/PaddlePaddle/PaddleOCR/blob/$paddle/ppocr/utils/dict/ppocrv6_dict.txt
ONNX Runtime $version, Microsoft Corporation (MIT)
https://pypi.org/project/onnxruntime/$version/
EOF
mv "$work/Sources.txt" PaddleOCR/Sources.txt
