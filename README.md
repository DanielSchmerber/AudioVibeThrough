# AudioVibeThrough

Stream PC sound to your tablet and use the tablet (and its headset) as a PC microphone.

## Download

Get the latest version from the [Releases page](https://github.com/DanielSchmerber/AudioVibeThrough/releases/latest):

- **Windows:** `AudioVibeThrough-…-Setup.exe`
- **Android:** `AudioVibeThrough-….apk`
- **macOS:** `AudioVibeThrough-….dmg`

## Audio drivers

### Windows: VB-CABLE

To use the tablet as a microphone on Windows, install the free VB-CABLE driver:

**[Download VB-CABLE](https://vb-audio.com/Cable/)**

Then choose "CABLE Input" as the microphone target in AudioVibeThrough, and "CABLE Output" as the microphone in apps like TeamSpeak or Discord. Sharing PC sound works without the driver.

### macOS: BlackHole

macOS cannot share its sound directly. Install the free [BlackHole 2ch](https://existential.audio/blackhole/) driver and choose it under "Share sound from". Using the tablet as a microphone needs a second virtual device, such as BlackHole 16ch.

## Build from source

Requires Flutter 3.29.2.

```
flutter pub get
flutter build windows --release
flutter build apk --release
flutter build macos --release
```
