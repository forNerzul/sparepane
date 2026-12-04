# Sparepane: development record

> Specification, decisions, measurements and review outcomes from the original ODD feature document.
> It was written while the project lived in a `tablet-display/` subfolder: paths like `tablet-display/mac/...` are `mac/...` here.
> Earlier entries call the project "Tablet Display"; it was renamed to Sparepane at the end.


Turn the SM-T535 tablet (Android 11, 32-bit armeabi-v7a, Snapdragon 400 / Adreno 305, 1280x800 @ 60 Hz,
hardware H.264 decoder `OMX.qcom.video.decoder.avc`) into an extra display of the Mac (M1 Pro, macOS 27.2,
Swift 6.4, Xcode), connected over USB through `adb reverse`, with touch on the tablet driving the Mac pointer.

## Specs

- **S1 — Extension, not mirroring.** User: "debe ser una extension de pantalla". The Mac must see the tablet
  as an additional display (it appears in System Settings → Displays and windows can be dragged onto it).
  Implemented with a virtual display (`CGVirtualDisplay`, private CoreGraphics API, as used by DeskPad/BetterDisplay)
  of 1280x800 @ 60 Hz, non-HiDPI, matching the tablet panel 1:1. The display exists only while the host runs.
- **S2 — Lowest possible latency.** User: "con la menor latencia posible". Pipeline:
  ScreenCaptureKit capture of the virtual display only → VideoToolbox hardware H.264 (real-time, no frame
  reordering/B-frames, low-latency rate control when available, keyframe on request and every ~2 s) → TCP with
  `TCP_NODELAY` over USB → Android `MediaCodec` hardware H.264 decode rendered straight to a `SurfaceView`.
  Never queue stale frames: the host drops a frame rather than letting the send queue grow beyond 1 pending
  frame; the client renders the newest decoded frame and drops older ones. H.264 only (the tablet's HEVC
  decoder is a slow hybrid one). Target: 60 fps, end-to-end ~40–60 ms on this tablet.
- **S3 — USB transport.** User chose USB (tablet Wi-Fi is 2.4 GHz). The host listens on **127.0.0.1 only**
  (never 0.0.0.0) on TCP port 7070; `adb reverse tcp:7070 tcp:7070` lets the tablet app connect to
  `127.0.0.1:7070` on the device. One client at a time; a new **authenticated** connection replaces the old one.
  **Session token** (L8: "Sí, token por sesión"): each run generates a random secret (≥128 bits) that the host
  and the tablet app must share; a client without the right token gets no video and cannot inject input, and an
  unauthenticated connection never replaces or disturbs the current client. Compare in constant time.
  The host takes the token from the environment (`TD_TOKEN`); without it the host refuses to start (except the
  diagnostic `TD_SELFTEST`). The app receives it as an intent extra `token` from `am start` and keeps the last one
  in private storage so it can reconnect; with no token it shows "Waiting for Mac… (start with run.sh)".
- **S4 — Touch → clicks on the Mac.** User selected "Touch → clics en la Mac" ("Tocar la tablet mueve y
  clickea en macOS (requiere permiso de Accesibilidad)"). One finger: down = move pointer only; the left button is
  pressed only when that finger moves (then dragged events) or lifts (tap = click) — L8 "Esperar antes de apretar":
  if a second finger arrives before that, it is a scroll with **no click at all**. Two fingers moving = scroll wheel
  (content follows the fingers). **Double click** (L8 "Sí"): two taps within the macOS double-click interval
  (`NSEvent.doubleClickInterval`) and close together (≤ ~16 stream px) produce click state 2 on the second click
  (triple likewise 3).
  Coordinates map from stream pixels to the virtual display's global bounds (`CGDisplayBounds`).
  Requires the Accessibility permission; if missing, the host prints how to grant it and keeps streaming
  video (touch is ignored, never crashes).
- **S5 — Protocol** (TCP, all integers big-endian):
  - Client → host hello: ASCII `TDSP`, u16 version=2, u16 width, u16 height (tablet panel pixels),
    u8 token length (1..64), token bytes (UTF-8). A wrong/missing token or version: host closes that connection only.
  - Host → client hello: ASCII `TDSP`, u16 version=2, u16 stream width, u16 stream height (sent only after auth).
  - Host → client video packet: u8 type (1 = codec config: SPS+PPS Annex-B; 2 = frame Annex-B),
    u8 flags (bit0 = keyframe), u64 presentation time µs, u32 payload length, payload.
    A config packet is always sent before the first keyframe and whenever parameters change.
  - Client → host input packet: u8 type (10 = touch), u8 action (0 down, 1 move, 2 up, 3 cancel),
    u8 pointer index (0 or 1), u8 pointer count, u16 x, u16 y (stream pixels).
  - Client → host u8 type 11 = request keyframe (sent after (re)connect or decoder reset). No payload.
- **S6 — Tablet app.** Fullscreen landscape activity, immersive (no status/navigation bars), keeps the screen
  on while streaming, reconnects automatically (retry every 1 s) when the host is absent or the connection drops,
  and shows a short status text ("Waiting for Mac…") while not streaming. Java, built without Gradle
  like `storage-widget/build.sh` (aapt2, javac, d8, zipalign, apksigner; minSdk/targetSdk 30).
- **S7 — Observability.** Both sides log every ~2 s: fps and average per-stage time (host: capture→encoded,
  encoded→sent; tablet: received→decoded). Tablet logs to logcat tag `TabletDisplay`.
- **S8 — One-command run.** `./run.sh` at the feature root: checks adb device, generates the session token,
  sets `adb reverse`, installs/starts the tablet app passing the token, builds (if needed) and runs the Mac host in the foreground; Ctrl-C stops the host and removes
  the virtual display. README explains permissions (Screen Recording, Accessibility) and usage.

- **S9 — Pointer latency.** User: "Funciona muy bien todo, lo unico que de repente me gustaria mejorar es la latencia al desplazar el mouse".
  The Mac pointer is drawn into the video, so it pays the whole pipeline; the dominant term is the tablet decoder
  holding ~3 frames (~45–50 ms received→decoded). Step 1 (T7): the decoder outputs each frame as soon as it is
  decoded (no reorder/DPB buffering), measured before/after with continuous frames. Step 2 (proposed to the user
  after measuring): draw the pointer locally on the tablet from position packets, capturing without the cursor.
- **S10 — Local pointer with the real cursor shape.** User chose: "Sí, con la forma real del cursor (recomendado)"
  ("La Mac manda la posición y la imagen del cursor cuando cambia (flecha, manito, cursor de texto, redimensionar).
  Se ve igual que en la Mac, sin retraso perceptible."). The host captures the display WITHOUT the cursor and sends,
  on the same authenticated connection: the pointer position (stream pixels) whenever it changes, plus a visibility
  flag (hidden when the pointer is not on the virtual display); and the cursor image (RGBA, with hotspot) whenever
  the system cursor changes. The tablet draws it in an overlay above the video, moving it as soon as a position
  arrives. Position packets are never queued behind stale ones (only the newest pending position is sent) and never
  dropped by the frame-drop rule. Protocol bumps to version 3 (S5 gains the new host→client packet types).
- **S11 — Efficiency and review follow-ups.** User approved ("Si") the proposal: "¿Querés que haga ahora esa tanda de
  mejoras, empezando por la carga innecesaria de la tablet y el consumo de batería?". (a) While only the pointer moves,
  the host must not send video frames whose image did not change (measured: 12–16 captured fps + ~22 repeat fps
  during pointer-only motion); repeats only follow frames with real content changes. (b) The cursor tracker must not
  poll at 240 Hz while no client is connected and should allow timer coalescing. (c) On entering the virtual display
  the tablet must get the new cursor image before the visible position. (d) Review advisories R3-002 (data race on
  CursorTracker.last), R4-003 (cursor stat counts written packets), R3-004 (overlay draws a consistent position),
  R3-005 (cursor render self-test never silently skips).

## Tasks

| ID | Specs | Route | Commit |
|----|-------|-------|--------|
| T1 | S1 S2 S3 S5 S7 — Mac host video: virtual display, capture, H.264 encode, loopback TCP server (`tablet-display/mac/`, SwiftPM executable) | gentle-ai-worker (parallel with T2) | 5592a8d (capture pending permission) |
| T2 | S2 S3 S5 S6 S7 + touch sending of S4 — Android receiver app (`tablet-display/android/`) | gentle-ai-worker (parallel with T1) | ac21d24 |
| T3 | S4 — Mac input injection (Accessibility check, CGEvent mouse/scroll). Risk: item 2 (injects input into the Mac) | gentle-ai-worker after T1, own commit, + gentle-ai-verify | 6bc612d (native review approved) |
| T7 | S9 — latency: decoder must not hold frames (SPS VUI bitstream_restriction rewrite on host + Qualcomm low-latency vendor keys on tablet), fix rendered-fps stat, before/after numbers — `mac/Sources/TabletHost/{Encoder,Selftest}.swift`, `android/src/dev/tablet/display/VideoDecoder.java` | gentle-ai-worker (parallel with T8) | 521c5a4 (partial: decoder still holds ~2 frames in motion) |
| T9 | S10 — local pointer: host cursor tracking + image, v3 packets, tablet overlay; measure pointer latency vs video | gentle-ai-worker, after T7 frees the device | ab708fa (native review approved) |
| T10 | S11 — skip unchanged frames, gate cursor polling, image-before-position, review advisories; measure before/after on device | gentle-ai-worker | e61b5df |
| T8 | S3 S6 hardening from T5 review: SIGPIPE, shutdown-without-ref on evict/replace, stale launch-intent token on recreate — `mac/Sources/TabletHost/{Server,main}.swift`, `android/src/dev/tablet/display/MainActivity.java` | gentle-ai-worker (parallel with T7) | 4d6c67a, 058da34 (native review approved) |
| T5 | S3 S5 (token auth, v2 hello) + replacement race fix — `tablet-display/mac/Sources/TabletHost/{Server,main,Protocol}.swift`, `tablet-display/android/**`. Risk: item 2 | gentle-ai-worker (parallel with T6), own commit + verify | 95e1c4b (native review approved) |
| T6 | S4 (deferred press, double click, MouseAction→CGEvent seam test incl. scroll sign) — `tablet-display/mac/Sources/TabletHost/{Gesture,Injector,Selftest}.swift` | gentle-ai-worker (parallel with T5) | cb76d96 |
| T4 | S8 — `run.sh` (token, opens host in Terminal.app), README, end-to-end check on the device, latency numbers | inline, after T5/T6 | (this commit) |

## Log

- **L1** (user, verbatim): "como puedo convertir mi tablet en un monitor mas de mi mac con la menor latencia posible? Podemos construir algo aqui?"
- **L2** Context found: tablet hardware H.264 decoder OK; HEVC decoder is `hevchybrid` (slow); tablet Wi-Fi on 2.4 GHz → USB. Mac M1 Pro macOS 27.2.1, Swift 6.4.2, Xcode installed; brew openjdk 27 (arm64) for Android builds; Android SDK build-tools 36.0.0, platform android-30.
- **L5** T2 worker (complete): on device, fake host + ffmpeg 1280x800@60 baseline clip: decoder OMX.qcom.video.decoder.avc, recv 60 fps / rendered 60 fps / dropped 0, avg received->decoded 45-50 ms (85-270 ms first second); touch packets tap/swipe received correctly; reconnect works. Decoder appears to hold ~3 frames; KEY_LOW_LATENCY had no visible effect. Hypothesis for T4 tuning: Qualcomm decoders buffer up to the DPB size unless the SPS VUI carries bitstream_restriction max_dec_frame_buffering=1 / max_num_reorder_frames=0 (technique used by Moonlight) -> rewrite SPS on the host. Multi-touch not exercisable via `input`.
- **L16** T10: cause of pointer-only frames = SCK reports real dirty rects for windows under the pointer while pixels change ≤ 2 levels (empty desktop: 0 frames). FrameDiff skips frames within ±2 of the last encoded frame inside the dirty union (pending keyframe always encodes). Pointer circle over a window: sent 39-43 fps -> 6-7 fps; cursor path unchanged (~200 packets/2 s, recv->onDraw ~6 ms). Static single change 73-113 ms (no stalls) before and after; synthetic continuous 60 fps, 0 dropped, ~48-52 ms. Idle host without client: 1.8-2.0% CPU -> 0.0%, idle wakeups -> 0-1. EnterGate (image before visible position), prime() so the first client gets image+position, tracker state on posQueue, cursor stat counts written packets, overlay immutable snapshots, fixed-cursor render self-test. Self-test OK (RED observed), server_probe exit 0. Committed e61b5df; assess medium, review not due. Open: tolerance 2 measured on Finder only; static screen still sends idle keyframe + 8 repeats every 2 s (~4.5 fps).
- **L15** User: "ejecute el script, por que se me esta entrecortando?". Diagnosis: tablet vanished from USB at 15:18 (not in system_profiler; battery 100%, 31 °C, so not battery); cursor pos/s irregular just before. User: "Ya esta funcionando bien, cerre ghostty y lo volvi a abrir"; symptom: "Solo moviendo el mouse". Measured with 120 Hz synthetic mouseMoved for 5 s: tablet ~105 position packets/s, ~62 overlay draws/s, recv->onDraw 5.5 ms avg (max 16 ms) -> pointer path smooth; earlier stutter attributed to the failing USB link (cause of the drop unknown: cable/port suspected). Found: pointer-only motion still yields 12-16 captured fps (status .complete) + ~22 repeat fps -> tablet decodes ~35 fps needlessly, real-frame decode ~80 ms. User approved follow-ups: "Si" -> S11/T10.
- **L14** T9: protocol v3 (type 3 position, type 4 RGBA cursor image, video flag bit1 = repeat); host polls pointer at 240 Hz (CGEvent location; event tap would need Input Monitoring), NSCursor.currentSystem at 1x, capture showsCursor=false, per-client newest-only cursor sends, hello queued under the swap lock; tablet CursorOverlay. Self-test 95 PASS (RED 24 on stubs); server_probe v3 exit 0 incl. no bytes before auth. Device: overlay arrow at (640,400) with capture 0 fps during pointer motion; pointer recv->onDraw ~8.3-9.2 ms continuous (max 17.8), 11.4 ms sparse; video received->decoded 50+ ms; I-beam switch over TextEdit; hidden off-display. Committed ab708fa; native review approved (lineage review-65e4441da844a9f5); advisory: R3-001/R4-002 stale cursor shape briefly on entering the display (image published async after position); R3-002 data race on CursorTracker.last; R3-003 no Android v3 parser test; R3-004 overlay fields not published atomically; R3-005 cursor render test SKIPs when unreadable; R4-001 240 Hz strict timer runs even with no client (idle wakeups); R4-003 cursor pos/s stat counts published not written.
- **L13** T7 final: removed ineffective SPS rewrite and vendor keys; kept trailing AUD (continuous 60 fps ~51 ms, 0 dropped); added host repeat-frame flush (RepeatPlanner: after 25 ms idle, 2 repeats after delta / 8 after keyframe): static isolated changes 3294 ms -> ~75 ms; idle CPU +0.7% of a core. Immediate repeats during motion rejected (decoder overload: 248 ms, 29 dropped). Tablet static stat polluted by held repeats -> repeat flag added to T9. Committed 521c5a4; assess medium, review not due.
- **L12** T7 first pass (partial): baseline continuous 60 fps avg received->decoded ~66-69 ms; SPS VUI rewrite (max_dec_frame_buffering 8->1) and Qualcomm vendor keys had no effect (OMX HAL rejects vendor extension: BadParameter); trailing AUD per frame cut it to ~50 ms (one frame); static single changes still appear ~4.25 s late (decoder holds ~2 frames, SCK sends no new frames). Follow-up in progress: remove ineffective code, keep AUD, host repeat-frame flush for static screens. User decision on pointer latency: "Sí, con la forma real del cursor (recomendado)" -> S10/T9.
- **L11** T8: SIGPIPE ignored; shutdowns under lock with ref held (eviction/replacement/drop); Android applies launch-intent token only on genuinely new launch (not recreate, not FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY); rejection hint. Independent verify: no blockers; live probe 14/14 (50 replacements, 20 bad peers, 20 RST mid-stream, eviction, no fd leak). Probe kept as mac/tests/server_probe.py. Committed 4d6c67a; native review approved (lineage review-1f74579997a69fff); advisory fixed in 058da34: probe exit code (R3-002) and hint wording since adb reverse makes an absent host look like a rejection (R3-001/R4-001). Open advisory: R3-003 probe replacement-by-RST branch not asserted; R3-004 no Android tests for token/hint logic.
- **L10** E2E (run.sh): real ScreenCaptureKit capture works through Ghostty permissions; tablet shows the Mac desktop as an extended display; user tested touch: "Funciona muy bien todo, lo unico que de repente me gustaria mejorar es la latencia al desplazar el mouse". T5 hardening (fd refcount, oldest-pending eviction, SIGHUP, 20 token/hello self-tests with RED) verified live with the verifier's probe script: all bad hellos closed without host hello and current client unaffected, eviction lets the tablet in under 8 pending, SIGHUP exit 0 + display gone, token never logged. Committed 95e1c4b; native review approved (lineage review-d30bb409a3967e67); advisory: R3-001 SIGPIPE can kill host on send to a shut-down socket; R3-002/R4-002 shutdown after unlock without ref (fd reuse window); R4-001 recreated activity re-applies stale launch-intent token; R1-001 other tablet apps can push a bogus token (DoS only); R1-002 eviction flood delays reconnect; R3-003 no Server socket tests.
- **L9** Permissions: user chose Ghostty ("no podria dejarlo en ghostty?"); checked by launching a probe via `open -na Ghostty`: screen_recording=true accessibility=true (Herdr also still has both). T6 complete: deferred press with 2 px slop, click counting 1..3 (16 px, NSEvent.doubleClickInterval, injectable clock), pure eventDescriptors with scroll wheel1=dy/wheel2=dx (content follows fingers; to confirm live), self-test 46 PASS incl. fuzz; RED observed on stubbed API. Committed cb76d96.
- **L8** (user, verbatim answers): token: "Sí, token por sesión (recomendado)"; two-finger scroll: "Esperar antes de apretar (recomendado)"; double click: "Sí (recomendado)". Also (user, verbatim): "no puedo lanzarlo desde otra terminal?" → permissions go to Terminal.app instead of Herdr; run.sh opens the host in Terminal.app.
- **L7** T3 verify: S3 met; S4 blocker = async button release lost on SIGINT/SIGTERM/capture failure. Fixed inline (releaseAllSync on both exit paths, current-connection guard for touches, stale comment, fuzz + Android-semantics self-tests). Live check: finger down -> LEFT_DOWN, SIGINT -> LEFT_UP. Self-test OK. Committed 6bc612d. Native review (risk, resilience, reliability) approved, lineage review-1b79a571986bed7d; advisory: R1-001 no auth (any local process or tablet app via adb reverse can inject clicks), R1-002/R3-001/R4-001 isCurrent check-then-act race on replacement, R3-002 no double-click, R3-003 MouseAction->CGEvent mapping and scroll sign untested. Also from verify: two-finger scroll begins with a click at the first finger.
- **L6** T3 worker (complete, uncommitted): GestureMachine + InputInjector (serial queue, HID tap), only fed by Server.onTouch; self-test 24/24 with observed RED (16 failures on stubs); Accessibility-missing path prints guidance and keeps streaming. Real CGEvent posting untested (permission missing); scroll direction may need flipping.
- **L4** T1 worker (partial): build, virtual display 1280x800@60 (appears/disappears), loopback-only listener, S5 framing and synthetic-source encode (60 fps, capture->encoded 10.4 ms) verified; real ScreenCaptureKit capture blocked: Screen Recording permission not granted to the launching app (terminal: Ghostty inside dev.herdr.app). Default mode came up 800x500; VirtualDisplay.selectMode forces 1280x800. Slice 5592a8d is ~716 lines (one indivisible host unit; above the ~400 guideline).
- **L3** (user, verbatim): "debe ser una extension de pantalla"; scope selected: "Touch → clics en la Mac"; path: "Construir el nuestro".
