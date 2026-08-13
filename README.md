<p align="center">
  <img src="assets/logo/banner.png" alt="xm5-head-tracking" width="640">
</p>

# xm5-head-tracking-macos

Head-tracked spatial audio on macOS for the Sony WF-1000XM5, using the earbuds'
own head-tracking sensor.

macOS never exposes that sensor — Sony's spatial audio works on iOS and Android
only. The buds do publish it over Bluetooth HID, so this reads it directly,
convolves audio through a measured HRTF, and counter-rotates the soundstage as
you turn your head. The result is audio that stays anchored to your laptop
rather than to your skull.

**Status: in development, not yet a product.** The audio engine, the binaural
renderer, head tracking and the menu-bar app all work and are verified on
hardware. The command-line tool remains, as the verification harness.

## Requirements

- macOS 14 or later, Apple silicon
- Sony WF-1000XM5 (firmware 6.1.0 verified)
- [BlackHole 2ch](https://github.com/ExistentialAudio/BlackHole) — the virtual
  device system audio is routed through

## Install

```bash
git clone https://github.com/okku007/xm5-head-tracking-macos.git
cd xm5-head-tracking-macos
./scripts/setup.sh
```

Needs Xcode command line tools and [BlackHole 2ch](https://existential.audio/blackhole/);
the script checks for both and tells you what is missing. It builds from source and
installs to `/Applications`, so nothing is ever quarantined and no Gatekeeper warning
appears.

## The app

A switch in the menu bar turns spatial audio on. It takes over your system output while
it runs and gives it back when you turn it off, quit, or unplug — including after a
force-quit, which the next launch notices and repairs.

The icon says what is happening, and the popover says it in words: tracking and its
rate, buds not being worn, head tracker disconnected, or looking for it. Press ⌥⌘R
anywhere to recentre. Open the window for calibration, live yaw/pitch/roll, the
real-time safety figures, and the log.

It renders through the SADIE II D1 measurements at 44.1 kHz, the same as the CLI.

## The command line

```bash
swift build -c release
swift run -c release xm5-latency devices    # check your audio devices
swift run -c release xm5-latency render     # start rendering
```

Set your system output to **BlackHole 2ch** and play something. Release builds
only: the renderer's real-time diagnostics are meaningless under `-Onone`.

## Known limitations

These are inherent, documented rather than fought:

- **Latency.** Bluetooth A2DP adds a large, unavoidable delay to the audio path.
  It is far outside what a game engine would accept, and in practice it is not
  perceptible for music and video, where nothing you do is synchronised to what
  you hear. It would be wrong for anything interactive.
- **Generic HRTF.** The bundled head-related impulse responses come from a
  measured dummy head, not from you. Sources to the sides are vaguer and sit
  slightly high. That is normal for non-personalised spatialisation.
- **The sensor is not always available.** The earbuds sometimes reconnect
  without advertising their head-tracking interface, and another device holding
  them over multipoint suppresses it entirely. Audio always keeps working; the
  tool tells you when tracking cannot start and offers to cycle the link.

## License

This project is licensed under the GNU Affero General Public License v3.0.
See [LICENSE](LICENSE) for details.

## Credits

HRTF data from the SADIE II database (University of York). See
[THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md) for licensing of bundled data.
