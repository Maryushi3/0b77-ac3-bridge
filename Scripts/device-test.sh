#!/bin/sh
# Hardware-free tests for DeviceRules: saved-device lookup, channel choice,
# speaker confirmation, aggregate routing and the layout watchdog.
# Usage: Scripts/device-test.sh
set -eu
cd "$(dirname "$0")/.."
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
# Top-level code is only allowed in a file named main.swift.
cp Scripts/device-main.swift "$T/main.swift"
swiftc Sources/ZeroB77/DeviceModel.swift "$T/main.swift" -o "$T/device" >"$T/build.log" 2>&1 || {
  cat "$T/build.log"; echo "build failed"; exit 1
}
"$T/device"
