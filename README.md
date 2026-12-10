<p align="center">
  <img src="design/icons/sparepane.png" alt="Sparepane icon" width="128" height="128">
</p>

<h1 align="center">Sparepane</h1>

<p align="center">
  Give a spare Android tablet or phone a second life as a <strong>low-latency extra display for your Mac</strong>:<br>
  over USB or Wi-Fi, extending (not mirroring) the desktop, with touch driving the Mac pointer.
</p>

Built and tuned on a Samsung Galaxy Tab 4 10.1 (SM-T535, Android 11, 32-bit, 1280×800), a Galaxy Z Flip5
(Android 16) and an Apple Silicon Mac. The Android app needs Android 11 or later and a hardware H.264 decoder.

## Features

- **A real extra display**: the Mac sees a new monitor (System Settings → Displays) sized for each device;
  dense phone panels get a HiDPI display.
- **USB or Wi-Fi, automatically**: USB when the cable is in (lowest latency), Wi-Fi otherwise; it switches by itself
  when you plug or unplug.
- **Touch**: tap = click, two quick taps = double click (three = triple), one finger = drag, two fingers = scroll.
- **Local pointer**: the Mac pointer, with its real shape, is drawn on the device as soon as it moves (~6–9 ms),
  without waiting for the video.
- **Paired and encrypted**: every device is paired once (by USB or by scanning a QR code) and everything travels
  encrypted; nothing else on your network can watch the screen or click.
- **Menu bar app** for the Mac, in English and Spanish, that asks before touching any Android device.

## Quick start

1. **Install the Mac app**: put `Sparepane.app` in `/Applications` (build it as shown below) and open it.
   A menu bar icon appears.
2. **Start**: menu → **Start**. The first time, macOS asks for **Screen & System Audio Recording** and
   **Accessibility** for Sparepane, and for access to its key in the **Keychain** (choose *Always Allow*).
3. **Connect a device by USB** (USB debugging enabled, the Mac allowed on the device). The menu asks
   *"<model> connected. Use it as a Sparepane screen?"* → **Use**. The Mac installs the Android app, opens it and
   pairs it. If Google Play Protect asks, choose **Install anyway**.
4. The device shows the extended desktop. Arrange it in **System Settings → Displays**.

**Wi-Fi only (no USB debugging needed):** install the APK on the device by hand, open Sparepane on it, tap
**Pair with a Mac** and scan the QR from the Mac menu → **Pair a screen…**. From then on it connects over Wi-Fi
on its own.

## Using it

| Menu item | What it does |
|---|---|
| Start / Stop | Creates or removes the extra display and the connection |
| Pair a screen… | Shows a single-use QR, valid for 5 minutes |
| Allow Wi-Fi connections | Listens on your local network (private addresses only) and advertises itself with Bonjour |
| HiDPI → Auto / On / Off | **Auto** (default): 1:1, and HiDPI only for panels wider than 1920 px. **Off**: always 1:1. **On**: HiDPI with the point size of a MacBook (about 127 points per inch, from the device's real physical size): a 1280×800 tablet of 172×108 mm becomes a 860×538 point display rendered at 1720×1076 and scaled to the panel. Remembered across launches; changing it while a device is connected reconnects it (a one or two second flicker, windows are rearranged) |
| Paired screens | Lists paired devices; remove one to revoke it |
| Devices | Per Android device seen on USB: **Use**, **Ignore** or **Forget** |
| Open at login | Starts Sparepane when you log in |

The menu bar icon shows the state: stopped, waiting for a screen, or connected. The menu follows the Mac's
language (English or Spanish). A **!** means a newly plugged
device is waiting for your answer; until you answer, the app only reads its model name.

## How it works

| Step | Where | What |
|---|---|---|
| Virtual display | Mac | `CGVirtualDisplay` (private CoreGraphics API) creates the extra monitor, sized from the device's panel and, since protocol v5, its real physical size in millimetres (1:1 up to 1920 px, HiDPI above; or per the HiDPI menu setting). Older apps and hosts do not connect to each other: reinstall the app on the device |
| Capture | Mac | ScreenCaptureKit, that display only, 60 fps max, without the pointer; visually unchanged frames are skipped |
| Encode | Mac | VideoToolbox hardware H.264, real time, no B-frames, keyframe on request; a few repeat frames flush the device decoder on static screens |
| Transport | USB / Wi-Fi | TCP over `adb reverse` on `127.0.0.1:7070`, or on the Mac's private LAN address; USB is preferred |
| Security | both | Protocol v5 (the tablet app and the Mac must both be updated: the `.app` bundles the APK; a v4 tablet and a v5 Mac do not connect): P-256 identities, ephemeral ECDH, HKDF-SHA256, AES-256-GCM records ([details](docs/PROTOCOL.md)) |
| Decode | Device | `MediaCodec` hardware H.264 straight to a `SurfaceView`, newest frame only |
| Pointer | Mac → device | Position (240 Hz poll, sent when it changes) and the real cursor image, drawn in an overlay |
| Touch | Device → Mac | Touch events become mouse events through Accessibility |

**Trust model.** A device can only connect after pairing, which needs either a USB-authorized Mac (adb) or you
scanning the QR shown on the Mac. Unpaired peers get nothing but the 71-byte handshake hello and cannot inject
input. The Mac's identity and the paired list live in the login Keychain; the device pins the Mac's key.
Wi-Fi listens only on private IPv4 addresses and only while *Allow Wi-Fi connections* is on.
See [`docs/PROTOCOL.md`](docs/PROTOCOL.md).

## Building

Requirements: Xcode (Swift), the Android SDK in `~/Library/Android/sdk` (platform-tools, build-tools 36, platform
android-36) and `brew install openjdk`.

```bash
# Android app (signed with your release key if present, else the debug key)
android/make-release-key.sh       # once: creates the release key (gitignored) and stores its password in the Keychain
android/build.sh                  # → android/build/sparepane.apk

# Mac app (bundles the APK, signs, verifies)
cd mac
SPAREPANE_SIGN_IDENTITY="Apple Development" ./build-app.sh   # → mac/build/Sparepane.app
ditto build/Sparepane.app /Applications/Sparepane.app
```

**Signing.** macOS ties Screen Recording, Accessibility and Keychain access to the app's signature. Sign with a
stable identity (an Apple Development certificate from a free Apple ID in Xcode → Settings → Accounts) so the
permissions survive rebuilds; ad-hoc builds are re-asked every time. Keep a backup of the Android release key:
an app signed with a different key has to be uninstalled before it can be updated.

**Play Protect.** The APK targets Android 16 and is release-signed, which keeps Play Protect quiet in most cases,
but a sideloaded app may still get an *Install anyway* prompt.

## Tests and diagnostics

```bash
cd mac && swift build -c release && TD_SELFTEST=1 .build/release/TabletHost   # Mac self-test
python3 -I mac/tests/verify_vectors.py docs/protocol-v4-vectors.json          # protocol test vectors
android/test.sh                                                               # Android JVM tests
./run.sh --pair                                                               # CLI host over USB (diagnostics)
```

The live probes in `mac/tests/` (`server_probe.py`, `pair_race_probe.py`, `lan_probe.py`) exercise the handshake,
pairing races and the LAN listener. Host-only diagnostics: `TD_PORT`, `TD_NO_CAPTURE=1`, `TD_SYNTHETIC=1`
(test pattern), `TD_WIFI`, `TD_HIDPI=auto|on|off` (HiDPI mode, overrides the menu setting without saving it; an invalid value means auto), `TD_CAPTURE_DEBUG=1`. The device logs to `adb logcat -s TabletDisplay`.

## Layout

| Path | What |
|---|---|
| `mac/` | SwiftPM host and menu bar app (`build-app.sh` builds `Sparepane.app`) |
| `android/` | Device app, built without Gradle (`build.sh`, `test.sh`, `make-release-key.sh`) |
| `design/icons/` | Icon sources and generated assets (`build.sh` regenerates them) |
| `docs/PROTOCOL.md` | Protocol v5, pairing and trust model |
| `docs/DEVELOPMENT.md` | Record of the first version: specs, decisions and measurements |
| `odd/tasks/` | Feature specifications and logs for later work |
| `run.sh` | Command-line host over USB, for diagnostics |

## Known limits

- `CGVirtualDisplay` is a private API: a macOS update may break it, and the app cannot go on the App Store.
- The device's hardware decoder adds most of the video latency (~50 ms on the Tab 4's Snapdragon 400); the pointer
  does not pay it because it is drawn locally.
- On 2.4 GHz Wi-Fi the video latency and jitter are noticeably worse than over USB.
- One device at a time.
