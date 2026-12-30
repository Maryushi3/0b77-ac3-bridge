#!/bin/sh
# Live loopback test of the real AudioBridge through BlackHole 16ch: encoded
# bursts must come back intact (single stream, multi-stream aggregate), plus
# start/stop churn and, with Homebrew ffmpeg, the subprocess engine and a
# killed ffmpeg child. Local only: needs BlackHole and microphone access for
# your terminal. Writes only to BlackHole (9-10) and, in "multi", silence to
# the aggregated device (ZB77_AGG_DEVICE=<name> picks it; default: the first
# other device with inputs and outputs).
# Usage: Scripts/loopback-test.sh
set -eu
cd "$(dirname "$0")/.."
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT

mkdir -p "$T/CZeroB77"
cat > "$T/CZeroB77/module.modulemap" <<MAP
module CZeroB77 {
    header "$PWD/Sources/CZeroB77/include/zb77.h"
    export *
}
MAP
clang -c -O2 -mmacosx-version-min=14.0 Sources/CZeroB77/zb77.c \
  -IThirdParty/include -ISources/CZeroB77/include -o "$T/zb77.o"
# Top-level code is only allowed in a file named main.swift.
cp Scripts/loopback-main.swift "$T/main.swift"
swiftc -O -target arm64-apple-macos14.0 -I "$T/CZeroB77" \
  Sources/ZeroB77/AudioBridge.swift Sources/ZeroB77/StaticEncoder.swift \
  Sources/ZeroB77/DeviceModel.swift Sources/ZeroB77/DeviceManager.swift Sources/ZeroB77/EncoderProcess.swift \
  "$T/main.swift" "$T/zb77.o" \
  ThirdParty/lib/libavformat.a ThirdParty/lib/libavcodec.a ThirdParty/lib/libavutil.a \
  -o "$T/loopback" >"$T/build.log" 2>&1 || {
  grep -v "search path" "$T/build.log"; echo "build failed"; exit 1
}

FAIL=0
run() { "$@" || { [ $? -eq 2 ] || FAIL=1; }; }
run "$T/loopback" single
run "$T/loopback" multi
run "$T/loopback" churn
if command -v ffmpeg >/dev/null 2>&1; then
  run env ZB77_SUBPROCESS=1 "$T/loopback" single
  run env ZB77_SUBPROCESS=1 "$T/loopback" killchild
else
  echo "SKIP: subprocess engine (no ffmpeg)"
fi
[ "$FAIL" -eq 0 ] && echo "LOOPBACK OK" || { echo "LOOPBACK FAILED"; exit 1; }
