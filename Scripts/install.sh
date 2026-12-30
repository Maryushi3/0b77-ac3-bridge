#!/bin/sh
# Install 0B77.app into /Applications and strip the quarantine flag, so
# Gatekeeper stops demanding Right-click → Open on every update.
# (Unsigned builds get quarantined on download; clearing the flag once per
# install is the whole trick. No paid signing involved.)
# Usage: Scripts/install.sh [path-to-0B77.app]  (default ./0B77.app)
set -eu
# Resolve the argument where the user typed it, before changing directory.
if [ $# -gt 0 ]; then
  SRC="$(cd "$1" 2>/dev/null && pwd -P)" || { echo "ERROR: no such folder: $1"; exit 1; }
else
  SRC="$(cd "$(dirname "$0")/.." && pwd -P)/0B77.app"
  [ -d "$SRC" ] || { echo "Run Scripts/bundle.sh first"; exit 1; }
fi
[ -x "$SRC/Contents/MacOS/0B77" ] || {
  echo "ERROR: $SRC is not 0B77.app (pass the app itself, not the folder or disk image around it)"
  exit 1
}
echo "Copying to /Applications (admin password needed)…"
DST="/Applications/0B77.app"
[ "$SRC" != "$DST" ] || { echo "ERROR: that is the installed copy itself"; exit 1; }
# Copy next to the old version, then swap: cp -R onto an existing bundle
# would nest the new app inside it and leave the old one in place.
sudo rm -rf "$DST.new"
sudo cp -R "$SRC" "$DST.new"
sudo rm -rf "$DST"
sudo mv "$DST.new" "$DST"
xattr -dr com.apple.quarantine "$DST" 2>/dev/null \
  || sudo xattr -dr com.apple.quarantine "$DST"
if pgrep -x 0B77 >/dev/null; then
  echo "0B77 is still running the old version: quit it and open it again."
fi
echo "Installed — launch from Applications or Spotlight, no approval dance."
