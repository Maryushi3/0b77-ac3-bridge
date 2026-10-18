# Third-party notices

0B77 itself is MIT-licensed (see `LICENSE`). It statically links parts of
FFmpeg, which keep their own license.

## FFmpeg 9.0.2 (libavcodec, libavformat, libavutil)

- License: GNU Lesser General Public License v2.1 or later — full text in
  `ThirdParty/COPYING.LGPLv2.1` (also inside the app bundle at
  `0B77.app/Contents/Resources/COPYING.LGPLv2.1`).
- Source: <https://ffmpeg.org/releases/ffmpeg-9.0.2.tar.xz>
  (SHA-256 `8c3850283eb25fa026482078a04051e0be17347b09ef81a0849bec15a96e002e`).
- Build: unmodified sources, configured by `Scripts/build-ffmpeg.sh` with only
  the native AC-3 encoder and the spdif muxer enabled; no GPL or nonfree
  components.
- Relinking: 0B77's complete source is public, so you can rebuild the app
  against a modified FFmpeg: change or replace the libraries in
  `ThirdParty/lib` (e.g. by editing `Scripts/build-ffmpeg.sh`), then run
  `Scripts/bundle.sh`.

FFmpeg is a trademark of Fabrice Bellard, originator of the FFmpeg project.
