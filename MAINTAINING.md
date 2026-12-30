# Maintaining 0B77

Building, architecture decisions, and the release process. User docs live in
`README.md`.

## Layout

```
Package.swift            SwiftPM package (product 0B77, target ZeroB77 —
                         Swift ids can't start with a digit)
Sources/ZeroB77/         ZeroB77App (entry + BridgeController), AppDelegate
                         (NSStatusItem + NSMenu UI), AudioBridge (HAL IO,
                         rings, pump), StaticEncoder (in-process AC-3),
                         EncoderProcess (ffmpeg-child fallback), DeviceModel
                         (device info + DeviceRules), DeviceManager
                         (CoreAudio enum + DeviceWatch), FocusriteLink
                         (Focusrite Control client), FocusriteGuard (mixer
                         model + S/PDIF check), BridgeSettings (UserDefaults),
                         L10n (PL/EN strings), MenuIcon (menu-bar grid)
Sources/CZeroB77/        C shim over libavcodec (ac3) + libavformat (spdif)
ThirdParty/              minimal static ffmpeg libs + headers
Scripts/                 bundle.sh, make-dmg.sh, release.sh,
                         release-notes.sh, install.sh, install-login-item.sh,
                         build-ffmpeg.sh, golden-test.sh (+ golden-main.c),
                         loopback-test.sh (+ loopback-main.swift),
                         guard-test.sh (+ guard-main.swift),
                         device-test.sh (+ device-main.swift)
LICENSE                  MIT (ours)
THIRD_PARTY_NOTICES.md   FFmpeg LGPL notice; bundled into the .app with
                         ThirdParty/COPYING.LGPLv2.1
Assets/0B77-master.png   icon master (1024); .icns is generated at bundle time
CHANGELOG.md             release notes source (`## [X.Y.Z]` sections)
```

No Xcode project — plain `swift build` with the CLT toolchain is enough.
Settings persist in UserDefaults (bundle id `moe.mary.0b77`).

## Decisions

- **BlackHole, not our own driver.** Six capturable channels need a virtual
  device; the alternative is a deprecated AudioServerPlugIn or a DriverKit
  system extension — a project of its own. Depending on BlackHole keeps this
  an app.
- **Shared output device.** No hog mode, no forced sample-rate/format changes
  — only warnings. The 18i20 keeps serving speakers (1–2) and system sounds.
- **Static encode, subprocess fallback.** `ThirdParty/` holds minimal static
  `libavcodec`/`libavformat`/`libavutil` (9.0.2, ac3 encoder + spdif muxer
  only — rebuild with `Scripts/build-ffmpeg.sh`). The app encodes in-process
  by default, so Homebrew ffmpeg is no longer a runtime dependency;
  `ZB77_SUBPROCESS=1` forces the old ffmpeg-child path (and only then does
  the "ffmpeg not found" preflight warning apply). Bundling the brew binary
  was rejected earlier: it is a stub over Cellar dylibs (`@rpath` surgery per
  update). `Scripts/golden-test.sh` proves byte-identity between the two
  engines. LGPL: the app is MIT and fully open, the tarball is pinned by
  SHA-256 in `build-ffmpeg.sh`, and the LGPL text + notice ship inside the
  bundle — that plus "rebuild with your own libs" is the compliance story.
- **Real-time IO path.** IOProcs are created with a `nil` queue, so they run
  on the HAL IO threads. They never allocate or block: preallocated input
  ring + frame slots, an `OSAllocatedUnfairLock` around index updates and
  memcpy-sized copies, a semaphore to wake the pump. One pump thread encodes;
  `stop()` joins it before closing the encoder (closing under a running
  encode used to trap). Channels are mapped per callback from each
  AudioBuffer's own `mNumberChannels` + its stream's virtual format, so
  multi-stream devices map correctly instead of writing past buffer ends.
- **Watchdog is event-driven.** While streaming, `DeviceWatch` registers HAL
  listeners (device list, is-alive, nominal rate, stream configuration,
  aggregate members) on both devices; any callback re-checks presence, rates
  and channel layout against what Start captured and stops on a mismatch. No
  polling.
- **Device decisions are pure functions.** `DeviceRules` (saved-device lookup,
  channel choice, speaker confirmation, routing problems, layout comparison)
  works on `ChannelPart`s: which real device sits behind which channels, also
  inside aggregates. Start re-checks everything on fresh state after each
  wait; nothing suspends between the last check and the running stream.
- **Focusrite mixer guard via Focusrite Control's server.** Focusrite
  Control (Gen 2/3 era) runs a root `FocusriteControlServer` on loopback
  (TCP 49152; announced on UDP 30096–30098 in reply to
  `<client-discovery app="SAFFIRE-CONTROL" version="4"/>`). Unofficial,
  reverse-engineered protocol (credit: raduvarga/Focusrite-Midi-Control,
  Rzbck/focusrite-control): frames are `Length=XXXXXX ` + XML;
  `client-details` → `device-arrival` (full schema) → `device-subscribe` →
  one full `<set>` dump, then live `<set>`s (meters ~25/s, ignored). Reading
  works unapproved; we never send `<set>`. Observed on an 18i20 3rd Gen /
  FC 3.27: only non-default values are sent (absent mute/solo = off, absent
  slot source = none), gains are dB strings (−128 = −∞), stereo mixes carry
  values on the L lane, stereo slots on the first slot. The check is a pure
  function (`FocusriteGuard.check`) and fails closed on anything unknown;
  the controller blocks Start on any issue and stops a running stream on any
  update that produces one (including losing the link). Talking USB to the
  device directly (the Linux scarlett2/FCP route) was rejected: it would
  compete with Focusrite Control for the device. Focusrite Control 2 (Gen 4)
  speaks a different, authenticated protocol — not supported.
- **System output switch is persisted.** Start stores the previous default
  output's UID (plus the one we switched to); stop/quit/SIGTERM restore it,
  and launch restores a leftover from a crash. Only our own switch is undone:
  if the user picked another output meanwhile, it stays. A previous output
  that is gone gets a hardware fallback (built-in first) and is restored when
  it returns, unless the user picked something else by then.
- **Unsigned distribution.** Ad-hoc signature, no notarization, no paid
  account — hence LaunchAgents instead of `SMAppService` for login items.
- **Update check, not auto-update.** The app polls the GitHub latest-release
  endpoint and offers a download link; installs stay manual. Full auto-update
  (Sparkle-style) is pointless unsigned: every replaced bundle re-triggers
  the Gatekeeper Right-click dance anyway, so "seamless" is unachievable
  without a paid account. Revisit only then.

## Tests

```sh
./Scripts/golden-test.sh [kbps]   # static encoder == ffmpeg CLI, byte for byte
./Scripts/loopback-test.sh        # live: real AudioBridge through BlackHole
./Scripts/guard-test.sh           # Focusrite guard rules, synthetic device
./Scripts/device-test.sh          # device rules (aggregates, saved devices)
```

The guard and device tests need nothing but swiftc (CI runs them). The golden test needs
Homebrew ffmpeg at the pinned version; CI runs it and
skips (with a notice) when brew has moved on — bump `build-ffmpeg.sh` then.
The loopback test is local only (BlackHole + microphone access for the
terminal): it checks every IEC burst on single-stream and multi-stream
(private aggregate) layouts, start/stop churn, the ffmpeg fallback and a
killed ffmpeg child.

## Build & release

```sh
swift build                    # sanity check
./Scripts/bundle.sh release    # 0B77.app; VERSION env bakes the plist version
./Scripts/make-dmg.sh 0.2.1    # DMG
./Scripts/release.sh 0.2.1     # above + annotated tag v0.2.1
```

CI (`macos-15`): every push/PR runs build + bundle + DMG smoke with the DMG
as artifact. Releases trigger **only** on strict `vX.Y.Z` tags — branch
pushes never ship. `release.sh` only tags and pushes; `release.yml` builds
and publishes (the script used to create the release too, racing CI). The release body comes from the matching `CHANGELOG.md`
section (write it under `## [Unreleased]` as you go); a missing section falls
back to generated notes.

## Backlog

Latency instrumentation vs the ~100 ms Python baseline; clock-drift fix (an
aggregate device with the DAC as clock master and drift correction on
BlackHole — resampling happens on PCM before encoding, so the bitstream stays
intact); Windows port (separate GUI, far future).
