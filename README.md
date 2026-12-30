<img src="Assets/0B77-master.png" width="128" alt="0B77 icon — the AC-3 sync word as cyan EL dots">

# 0B77

*Bitstream, bridged.*

Menu-bar macOS app that plays movie surround sound through your S/PDIF-fed
receiver. It captures 6-channel audio from a virtual input, encodes it to AC-3
on the fly, and puts the result on a chosen stereo pair of your output device.

## You need

- macOS 14+, Apple Silicon
- [BlackHole 16ch](https://github.com/ExistentialAudio/BlackHole) —
  `brew install blackhole-16ch`
- ffmpeg is **not** needed: the AC-3 encoder is built in. (`brew install ffmpeg`
  only if you force the old subprocess engine with `ZB77_SUBPROCESS=1`.)
- Microphone permission for 0B77 (System Settings → Privacy & Security →
  Microphone). macOS demands it for *any* audio capture, even virtual cables.
  The app asks on first Start.

One-time setup in Audio MIDI Setup:

- BlackHole 16ch: 48000 Hz, speakers as 5.1 (most likely the default) — then
  select it as your movie player's output.
- Your DAC: 48000 Hz, system volume 100%.

## Install

```sh
./Scripts/install.sh   # copies to /Applications, clears quarantine
```

This also strips the download quarantine flag, so Gatekeeper stops demanding
Right-click → Open on every update. (Unsigned builds get quarantined on
download; clearing the flag once per install is the whole trick.)

Made by Mary, with help of Meta Spark 1.3.

```sh
./Scripts/install-login-item.sh              # uses /Applications/0B77.app
./Scripts/install-login-item.sh --uninstall  # remove again
```

## Use

Pick input (your 6ch virtual device), output, and the channel pair carrying
the S/PDIF feed (e.g. 9–10 on an 18i20 whose mixer routes them to S/PDIF),
then start. The device lists refresh every time you open the menu, so
hot-plugged devices just show up. Your picks are remembered: while a picked
device is unplugged the menu shows it as not connected, and it comes back by
itself once it returns. Starting routes the system output to the
bridge input automatically; stopping or quitting puts the previous output
back (unless you picked another one in the meantime; if the previous one is
gone, the built-in speakers take over until it returns). The menu icon shows a
dim dot grid when idle and a lit cyan grid while streaming; the Status
submenu reports buffer fill, dropouts, and input level.

Devices with several streams (aggregate devices, some USB interfaces) work
too: channel numbers count across all streams, in the order Audio MIDI Setup
lists them.

Safety rules the app enforces:

- Input and output can't be the same device, also not inside an aggregate or
  multi-output device.
- Pairs that include channel 1 or 2 of a device (your speakers) ask for
  confirmation on every Start: encoded AC-3 there is full-scale noise.
- In an aggregate device the pair must sit on one member, with drift
  correction off for it (resampling breaks AC-3).
- Unplugging a device, flipping a sample rate or changing a device's channel
  layout or aggregate members stops the bridge immediately; verify devices and channels, start
  again.
- The output device stays shared with the system: nothing else gets muted or
  reconfigured. Keeping other apps off your S/PDIF pair is on you.

## Focusrite mixer guard

With a Focusrite interface as the output (Scarlett 2nd/3rd Gen and others
that use **Focusrite Control**, not Focusrite Control 2), 0B77 reads the
mixer live from Focusrite Control and refuses to stream unless the S/PDIF
output carries your output pair and nothing else:

- S/PDIF L/R fed straight from Playback *n*/*n+1*, **or** from one stereo mix
  in which the only audible input is the stereo input Playback *n*–*n+1* at
  0 dB, centred.
- Every other input in that mix muted (a fader at −∞ or a solo on the pair
  counts as silent), no talkback into the mix or onto S/PDIF, S/PDIF output
  not muted, digital mode S/PDIF (not Dual ADAT), clock locked at 48 kHz.

Start is blocked with a list of what's wrong (also shown in the Status
submenu). While streaming, any mixer change that breaks a rule stops the
AC-3 stream immediately — e.g. unmuting Playback 1–2 in the S/PDIF mix to go
back to stereo/upmix on the receiver. It fails closed: if Focusrite Control
isn't running or its state can't be read, there's no stream.

Aggregate and multi-output devices that contain a Focusrite interface are
checked the same way, for pairs that land on the interface.

0B77 only reads; it never changes the mixer. It shows up in Focusrite
Control under Remote Devices as "0B77"; approving it isn't needed.

## No sound?

- Start refused with "Focusrite mixer check failed" → fix what the list
  says in Focusrite Control (typically: mute everything but your pair in the
  mix that feeds S/PDIF), then Start again.
- Status reports silent input (`in silent`) → nothing is being captured. Grant the
  microphone permission and play something into BlackHole.
- Receiver doesn't lock onto the stream → both devices must actually run at
  48 kHz (check Audio MIDI Setup, not just the app's warnings).
- Bridge stopped with an "audio device changed" message → replug or
  sample-rate flip; verify devices and channels and start again.
- System output stuck on BlackHole → 0B77 was force-killed (`kill -9`, a
  crash) and couldn't switch it back. Launching 0B77 again restores it; or
  pick your output in System Settings → Sound.

## Setup the app can't do for you

- **Bit-exact pair.** The S/PDIF pair must reach the receiver untouched:
  device volume 100% (Audio MIDI Setup), no other app playing to those
  channels, and on interfaces with a mixer (e.g. Focusrite Control) route
  the playback pair straight to the S/PDIF output, not through a mix bus with
  gain or effects. Anything that changes a sample turns AC-3 into noise.
- **Two clocks.** BlackHole and your DAC each run on their own clock, so they
  drift apart by a sample or two every second. The bridge absorbs it by dropping or
  repeating a whole frame now and then (the `dropped` / `underruns`
  counters), which can show up as a brief receiver re-lock every several
  minutes. Expected, not a fault.

## License

MIT (see `LICENSE`). The built-in AC-3 encoder is FFmpeg, statically linked
under LGPL-2.1 — see `THIRD_PARTY_NOTICES.md`.
