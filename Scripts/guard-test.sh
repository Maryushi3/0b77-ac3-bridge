#!/bin/sh
# Hardware-free tests for the Focusrite mixer guard (FocusriteGuard.check):
# every routing / mute / solo / gain / talkback rule against a synthetic
# 18i20-shaped device. No Focusrite Control, no audio devices needed.
# Usage: Scripts/guard-test.sh
set -eu
cd "$(dirname "$0")/.."
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
# Top-level code is only allowed in a file named main.swift.
cp Scripts/guard-main.swift "$T/main.swift"
swiftc -O Sources/ZeroB77/FocusriteGuard.swift "$T/main.swift" -o "$T/guard" >"$T/build.log" 2>&1 || {
  cat "$T/build.log"; echo "build failed"; exit 1
}
"$T/guard"
