#!/bin/bash
source "$(dirname "$0")/dependencies.sh"
dir="$rig/media"
prefix="$rig/deps"
licenses="$prefix/licenses/Media"
stamp="$(shasum -a 256 "$root/media.sh" "$root/dependencies.sh") $(uname -m) $(xcrun --sdk macosx --show-sdk-version)"
if [[ -f "$dir/installed" && $(cat "$dir/installed") == "$stamp" ]]; then
    ok=1
    for name in avcodec avformat avutil swscale swresample dav1d freetype fontconfig lz4 png16 brotlidec brotlicommon; do
        [[ -f "$prefix/lib/lib$name.dylib" ]] || ok=0
    done
    if [[ $ok == 1 ]]; then exit 0; fi
fi
sources="$dir/src"
mkdir -p "$sources" "$licenses"
extract dav1d videolan/dav1d/tar.gz/refs/tags/1.6.0 e3793e721f13318e5793f6c6d38dd4584a53870b24a39af76f1ad2cb2c6d294a
extract lz4 lz4/lz4/tar.gz/refs/tags/v1.11.1 683fed08a844ad012196381e40badf80c0bbe4962959761416d41c9e67d77ec7
extract brotli google/brotli/tar.gz/refs/tags/v1.2.1 98d35d11a78dc453aebb7d10c3748f3f73ff78c8267c0dc697b8631f67bf7e8f
extract libpng pnggroup/libpng/tar.gz/refs/tags/v1.6.59 2540302a1844ad2b2b501977abecfa850f265f97b78f065a712ab4074a89f5b5
extract fontconfig fontconfig/fontconfig/tar.gz/refs/tags/2.17.1 82e73b26adad651b236e5f5d4b3074daf8ff0910188808496326bd3449e5261d
extract freetype freetype/freetype/tar.gz/refs/tags/VER-2-14-3 dc49de6b01a266eef4876a4dd34d9842c475d3e28ff2eff63bd2fb760ab56261
extract ffmpeg-git FFmpeg/FFmpeg/tar.gz/refs/tags/n8.1.2 9fd092511605bbebafe095ea6d38d9e40f34d12f7386e1258372df8be0576eb7

if [[ ! -x "$dir/tools/bin/meson" ]]; then
    echo 'meson==1.9.2 --hash=sha256:1a284dc1912929098a6462401af58dc49ae3f324e94814a38a8f1020cee07cba' > "$dir/requirements.txt"
    python3 -m pip --isolated install --disable-pip-version-check --index-url https://pypi.org/simple --cache-dir "$rig/pipcache" \
        --require-hashes --only-binary=:all: --no-deps --target "$dir/tools" -r "$dir/requirements.txt"
fi
export PYTHONPATH="$dir/tools" PATH="$dir/tools/bin:$PATH"
export PKG_CONFIG_LIBDIR="$prefix/lib/pkgconfig" PKG_CONFIG_PATH=""
export LDFLAGS="-Wl,-headerpad_max_install_names"
build_cmake() {
    local name="$1"
    shift
    cmake -S "$sources/$name" -B "$dir/$name" -G Ninja -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_INSTALL_PREFIX="$prefix" -DBUILD_SHARED_LIBS=ON -DCMAKE_INSTALL_NAME_DIR=@rpath "$@"
    cmake --build "$dir/$name" --parallel "$jobs"
    cmake --install "$dir/$name"
}
build_meson() {
    local name="$1" src="$2"
    shift 2
    meson setup "$dir/$name" "$sources/$src" --prefix "$prefix" --libdir lib --buildtype release \
        --default-library shared --wrap-mode=nodownload -Db_ndebug=true "$@"
    ninja -C "$dir/$name" -j "$jobs" install
    local library="$prefix/lib/lib$name.dylib"
    local id=$(otool -D "$library" | tail -1)
    install_name_tool -id "@rpath/${id##*/}" "$library"
}
# The Apple SDK provides zlib without pkg-config metadata.
mkdir -p "$PKG_CONFIG_LIBDIR"
zversion=$(awk '/^#define ZLIB_VERSION / { gsub(/"/, "", $3); print $3 }' "$(xcrun --sdk macosx --show-sdk-path)/usr/include/zlib.h")
test -n "$zversion"
printf 'Name: zlib\nDescription: macOS zlib\nVersion: %s\nLibs: -lz\n' "$zversion" > "$PKG_CONFIG_LIBDIR/zlib.pc"
build_cmake libpng -DPNG_TESTS=OFF -DPNG_TOOLS=OFF -DPNG_STATIC=OFF
build_cmake brotli -DBROTLI_DISABLE_TESTS=ON
build_meson lz4 lz4/build/meson -Dossfuzz=false
build_meson dav1d dav1d -Denable_tests=false -Denable_tools=false
build_meson freetype freetype -Dzlib=system -Dbrotli=enabled -Dpng=enabled -Dharfbuzz=disabled
build_meson fontconfig fontconfig -Ddoc=disabled -Dnls=disabled -Dtools=disabled -Dtests=disabled -Dcache-build=disabled
cp "$sources/dav1d/COPYING" "$licenses/dav1d.txt"
cp "$sources/freetype/docs/FTL.TXT" "$licenses/FreeType.txt"
cp "$sources/fontconfig/COPYING" "$licenses/fontconfig.txt"
cp "$sources/lz4/lib/LICENSE" "$licenses/lz4.txt"
cp "$sources/brotli/LICENSE" "$licenses/brotli.txt"
cp "$sources/libpng/LICENSE" "$licenses/libpng.txt"
cp "$sources/ffmpeg-git/COPYING.LGPLv2.1" "$licenses/FFmpeg-LGPL-2.1.txt"
cp "$sources/ffmpeg-git/LICENSE.md" "$licenses/FFmpeg-LICENSE.md"

# Decode-only profile from MirageWallpaper 1.1.7 scripts/build_ffmpeg.sh, © 2026 王孝慈.
mkdir -p "$dir/ffmpeg"
cd "$dir/ffmpeg"
HWACCELS="h264_videotoolbox,hevc_videotoolbox,vp9_videotoolbox,av1_videotoolbox,mpeg2_videotoolbox,mpeg4_videotoolbox,prores_videotoolbox"
DECODERS="h264,hevc,vp8,vp9,av1,libdav1d,mpeg1video,mpeg2video,mpeg4,msmpeg4v1,msmpeg4v2,msmpeg4v3,wmv1,wmv2,wmv3,vc1,theora,prores,mjpeg,flv,h263,h263i,rawvideo,qtrle,ffv1,utvideo,huffyuv,png,apng,gif,webp,bmp,tiff,targa,ppm,qoi,aac,aac_latm,mp3,mp3float,mp2,mp1,opus,vorbis,flac,alac,ac3,eac3,wmav1,wmav2,wmapro,pcm_s16le,pcm_s16be,pcm_s24le,pcm_s24be,pcm_s32le,pcm_s32be,pcm_f32le,pcm_f32be,pcm_f64le,pcm_u8,pcm_s8,pcm_mulaw,pcm_alaw,adpcm_ms,adpcm_ima_wav,amrnb,amrwb"
DEMUXERS="mov,matroska,avi,flv,mpegts,mpegps,mpegvideo,ogg,asf,mp3,wav,flac,aac,aiff,gif,apng,image2,mjpeg,rawvideo,h264,hevc,ivf,nut"
PARSERS="h264,hevc,vp8,vp9,av1,mpeg4video,mpegvideo,mpegaudio,aac,aac_latm,opus,vorbis,flac,ac3,vc1,mjpeg,png,webp,gif,bmp"
BSFS="h264_mp4toannexb,hevc_mp4toannexb,vp9_superframe,vp9_superframe_split,av1_frame_merge,av1_frame_split,av1_metadata,aac_adtstoasc,extract_extradata,null"
"$sources/ffmpeg-git/configure" --prefix="$prefix" --install-name-dir=@rpath \
    --cc=/usr/bin/clang --host-cc=/usr/bin/clang --sysroot="$(xcrun --sdk macosx --show-sdk-path)" \
    --enable-shared --disable-static --disable-programs --disable-doc --disable-debug \
    --disable-avdevice --disable-avfilter --disable-network --disable-autodetect --disable-everything \
    --disable-encoders --disable-muxers --disable-devices --disable-filters --disable-securetransport \
    --disable-audiotoolbox --disable-coreimage --disable-metal --disable-appkit --disable-avfoundation \
    --disable-sdl2 --disable-xlib --disable-libxcb --disable-bzlib --disable-lzma --disable-iconv \
    --enable-zlib --enable-videotoolbox --enable-libdav1d --enable-protocol=file \
    --enable-demuxer="$DEMUXERS" --enable-decoder="$DECODERS" --enable-parser="$PARSERS" \
    --enable-hwaccel="$HWACCELS" --enable-bsf="$BSFS"
make -j"$jobs"
make install
printf '%s\n' "$stamp" > "$dir/installed"
