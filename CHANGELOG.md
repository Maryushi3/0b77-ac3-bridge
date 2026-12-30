# Changelog

Release descriptions come from the section matching the tag. Write it when
you cut the release; if it's missing, GitHub auto-generates notes instead.

## [Unreleased]

## [0.2.1] - 2026-12-30

- Fix: memory leak while a Focusrite output was selected (gigabytes over a few
  days); same leak in the ffmpeg fallback engine while streaming
- Fix: launching before the audio interface was ready switched to another
  output and overwrote the saved channel pair. A missing device now shows as
  "not connected" and is reselected when it returns; the saved pair survives
  outputs with fewer channels
- Fix: system sound stayed on BlackHole when the previous output was gone at
  stop. The built-in speakers take over, and the previous output is restored
  when it returns
- Fix: `install.sh` left the old version in place when updating; it also
  refuses anything that isn't 0B77.app and resolves relative paths correctly
- Fix: crash on infinite input samples
- Aggregate and multi-output devices: the Focusrite mixer guard covers
  interfaces inside them, and Start refuses pairs across two devices, drift
  correction on the output, and outputs that contain the input. Changing the
  members while streaming stops the bridge
- Starting on channel 1 or 2 asks in a dialog instead of a second menu press
- Start checks devices again after every dialog and wait; device and channel
  picks are locked meanwhile
- Raising the buffer while streaming takes effect right away (at most one
  short gap)
- The status submenu updates while the menu is open
- Device picks are saved right away, not only after a successful Start
- "Check for Updates" always shows a result; background checks run daily
- Fix: About opened behind other windows, the menu-bar icon was blank for a
  second at launch, the Polish UI said "Stopped"
- Fix: a hung ffmpeg child (fallback engine) is now killed on stop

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

