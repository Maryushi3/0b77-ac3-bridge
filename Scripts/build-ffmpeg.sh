#!/bin/sh
# Reproducible minimal ffmpeg static build: libavcodec + libavformat (spdif
# muxer) + libavutil, with ONLY the native AC-3 encoder + spdif muxer enabled.
# No external libs, no GPL components -> LGPL 2.1.
# Keep this script + the pinned version as the compliance story (see MAINTAINING).
# Output: ThirdParty/lib/*.a, ThirdParty/include/**  (~10 MB, committed).
# Usage: Scripts/build-ffmpeg.sh   (needs: clang, make, curl — CLT is enough)
set -eu
cd "$(dirname "$0")/.."

VER="9.0.2"
TARBALL="ffmpeg-$VER.tar.xz"
URL="https://ffmpeg.org/releases/$TARBALL"
# Pinned; matches Homebrew's ffmpeg 9.0.2 formula. Bump together with VER.
SHA256="8c3850283eb25fa026482078a04051e0be17347b09ef81a0849bec15a96e002e"
ROOT="$PWD"
WORK="$ROOT/tmp/ffmpeg-src"
OUT="$ROOT/ThirdParty"

command -v clang >/dev/null || { echo "needs Xcode CLT (clang)"; exit 1; }
# Match the app's deployment target so the .a files link cleanly for macOS 14+.
export MACOSX_DEPLOYMENT_TARGET=14.0
mkdir -p "$WORK" "$OUT"
cd "$WORK"
[ -f "$TARBALL" ] || curl -fsSL -o "$TARBALL" "$URL"
echo "$SHA256  $TARBALL" | shasum -a 256 -c - >/dev/null || {
  echo "SHA-256 mismatch for $TARBALL (expected $SHA256)"; rm -f "$TARBALL"; exit 1
}
rm -rf "ffmpeg-$VER"
tar xf "$TARBALL"
cd "ffmpeg-$VER"
./configure \
  --disable-everything --disable-programs --disable-doc \
  --disable-avdevice --disable-avfilter \
  --disable-swscale --disable-swresample --disable-network --disable-autodetect \
  --enable-encoder=ac3 --enable-muxer=spdif \
  --enable-static --disable-shared \
  --arch=arm64 --target-os=darwin --cc=clang \
  --prefix="$WORK/out" >/dev/null
make -j"$(sysctl -n hw.ncpu)" >/dev/null
make install >/dev/null
rm -rf "$OUT/lib" "$OUT/include"
mkdir -p "$OUT/lib"
cp libavcodec/libavcodec.a libavformat/libavformat.a libavutil/libavutil.a "$OUT/lib/"
cp -R "$WORK/out/include" "$OUT/include"
cp COPYING.LGPLv2.1 "$OUT/"
echo "ThirdParty libs ready:"
ls -la "$OUT/lib/"
