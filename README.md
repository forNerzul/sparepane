# Tablet Display

Use the Samsung Galaxy Tab 4 (SM-T535) as an **extra display** of the Mac over USB,
with touch driving the Mac pointer.

```bash
cd tablet-display && ./run.sh
```

That is all once the one-time setup below is done. To stop, press **Ctrl-C** in the
Ghostty window the script opened (or close the window).

## One-time setup

1. **Tablet:** USB debugging on (Settings → Developer options), connected by a data cable,
   and the computer allowed when the tablet asks.
2. **Mac tools:** Xcode (Swift), Android SDK in `~/Library/Android/sdk` (platform-tools,
   build-tools 36.0.0, platform android-30), and `brew install openjdk`.
3. **Mac permissions for Ghostty** (System Settings → Privacy & Security):
   - **Screen & System Audio Recording**, so the host can capture the virtual display.
   - **Accessibility**, so touches become clicks. Without it video still works and touch is ignored.

   macOS grants these to the app that launches the host, which is why `run.sh` starts it in
   its own Ghostty window. Anything else you run in Ghostty gets them too. To use another
   terminal instead: `TD_TERMINAL_APP=Terminal ./run.sh` (and grant that app instead).

## Using it

- The tablet appears as **Tablet Display** (1280×800, 60 Hz) in System Settings → Displays.
  Drag it to match where the tablet sits. It exists only while the host runs.
- **Touch:** tap = click, two quick taps = double click (three = triple), one finger dragging =
  drag, two fingers = scroll (content follows the fingers).
- `./run.sh --rebuild` reinstalls the tablet app after changing it.

## How it works

| Step | Where | What |
|---|---|---|
| Virtual display | Mac | `CGVirtualDisplay` (private CoreGraphics API) creates the extra monitor |
| Capture | Mac | ScreenCaptureKit, that display only, 60 fps max |
| Encode | Mac | VideoToolbox hardware H.264, real time, no B-frames, keyframe on request |
| Transport | USB | TCP on `127.0.0.1:7070`, tunneled with `adb reverse`; never on the network |
| Decode | Tablet | `MediaCodec` hardware H.264 straight to a `SurfaceView`, newest frame only |
| Touch | Tablet → Mac | Touch packets become mouse events through Accessibility |

**Security:** the host listens on loopback only, and every run generates a random session token
that the host and the app must share. Without it a client gets no video and cannot click.

**Logs:** the host prints stats every 2 s (also in `$TMPDIR/tablet-display-host.log`);
the tablet logs to `adb logcat -s TabletDisplay`.

## Layout

- `mac/`: SwiftPM host (`swift build -c release`; `TD_SELFTEST=1 .build/release/TabletHost` runs the self-test)
- `android/`: receiver app, built without Gradle (`./build.sh install`)
- `run.sh`: one-command start
- Spec and history: `../odd/tasks/tablet-display.md`

## Known limits

- `CGVirtualDisplay` is a private API: a macOS update may break it.
- The tablet's hardware decoder adds most of the latency (~45–50 ms measured with a test clip).
- Diagnostics only: `TD_PORT`, `TD_NO_CAPTURE=1`, `TD_SYNTHETIC=1` (test pattern) on the host.
