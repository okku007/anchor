# xm5-head-tracking-macos

Head-tracked spatial audio on macOS for the Sony WF-1000XM5, using the earbuds'
own head-tracking sensor.

macOS never exposes that sensor — Sony's spatial audio works on iOS and Android
only. The buds do publish it over Bluetooth HID, so this reads it directly,
convolves audio through a measured HRTF, and counter-rotates the soundstage as
you turn your head. The result is audio that stays anchored to your laptop
rather than to your skull.

**Status: in development, not yet a product.** The audio engine, the binaural
renderer, and head tracking all work and are verified on hardware. There is no
app yet — today it is a command-line tool. A menu-bar and standalone UI is the
next stage.

## Requirements

- macOS 14 or later, Apple silicon
- Sony WF-1000XM5 (firmware 6.1.0 verified)
- [BlackHole 2ch](https://github.com/ExistentialAudio/BlackHole) — the virtual
  device system audio is routed through

## Building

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

## Credits

HRTF data from the SADIE II database (University of York). See
[THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md) for licensing of bundled data.
