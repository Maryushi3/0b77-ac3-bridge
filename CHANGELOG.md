# Changelog

Release descriptions come from the section matching the tag. Write it when
you cut the release; if it's missing, GitHub auto-generates notes instead.

## [Unreleased]

## [0.2.0] - 2026-10-18

- Focusrite mixer guard: with a Focusrite interface as output, 0B77 reads
  the mixer live from Focusrite Control and refuses to start unless S/PDIF
  carries only the output pair (unmuted, 0 dB, centred; everything else in
  the feeding mix muted; no talkback; S/PDIF mode; clock locked at 48 kHz).
  Any mixer change that breaks this while streaming stops the AC-3 stream.
  Fails closed when Focusrite Control isn't reachable.
- Fix: channel counts and channel mapping on multi-stream devices (aggregate
  devices, some USB interfaces); previously garbage counts and writes past
  the end of the device buffer
- Fix: crash on Stop while the encoder was mid-frame
- Fix: double-clicking Start could leave an orphaned bridge running and lose
  the system-output restore
- Fix: a failing in-process encoder now stops the bridge with its error
  instead of streaming silence
- Fix: device lists refresh on every menu open (hot-plug); a replugged
  device stays selected
- Fix: system output is restored after SIGTERM / Ctrl-C, and on next launch
  after a crash; a manual output change made while streaming is respected
- Fix: no "ffmpeg not found" warning when the built-in encoder is in use
- Audio callbacks now run on the real-time HAL thread without allocating
- `release.sh` no longer races the release workflow
- The ch 1–2 confirm expires after 15 s or when the output pair changes
- Watchdog uses HAL property listeners instead of polling, and also stops on
  channel-layout changes
- Float input converts to 16-bit with rounding on the encoder's own scale
  (16-bit content round-trips exactly)
- MIT license; FFmpeg LGPL notice ships in the app bundle; ffmpeg source
  tarball pinned by SHA-256
- CI runs the golden test; new `Scripts/loopback-test.sh` live regression test

## [0.1.1] - 2026-10-16

- Native menu-bar menu with submenus, standard About panel
- In-process AC-3 encode; system output auto-switches in and back out
- Separate input 5.1-bank and output pair selection

## [0.1.0] - 2026-10-15 - first public release

First native release. Menu-bar app replacing the Python prototype:

- CoreAudio HAL capture (6ch BlackHole) → Homebrew ffmpeg AC-3/SPDIF →
  stereo pair on the 18i20 (ch 9–10), shared-device safe (no hog, no forced
  reconfiguration)
- Safeguards: same-device block, two-step confirm on ch 1–2, replug /
  sample-rate watchdog, silence-until-first-frame
- Mic-permission request (TCC gates even virtual inputs) + live input meter
- Polish + English UI, Z5500-themed EL-dot icon, live menu-bar grid
- Drag-and-drop DMG installer (background art, Applications shortcut)
- Update check: notifies about newer GitHub releases, installs stay manual
- Login item via LaunchAgents, unsigned DMG distribution

