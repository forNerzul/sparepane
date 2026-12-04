# Sparepane over USB or Wi-Fi, with a Mac menu bar app

Add a Wi-Fi transport next to USB (automatic choice), secure both with one paired, encrypted channel, pair over Wi-Fi
by scanning a QR code, and replace the terminal + run.sh workflow with a native macOS menu bar app.
Background, current architecture and measurements: `docs/DEVELOPMENT.md` (previous feature, protocol v3).

## Specs

- **S1 — USB or Wi-Fi.** User: "Quiero que se pueda usar a traves de usb o wifi". Both transports carry the same
  protocol. USB keeps `adb reverse` (needs USB debugging, as today). Wi-Fi needs no USB debugging: the tablet app is
  opened by hand and reconnects by itself once paired.
- **S2 — Automatic mode.** User chose "Automático (recomendado)": "Si la tablet está enchufada con depuración USB,
  usa USB; si no, Wi-Fi. Cambia solo al enchufar/desenchufar." The tablet tries USB (`127.0.0.1:7070` through
  `adb reverse`) first and falls back to the Wi-Fi host it discovered; a USB connection, when it appears, is preferred.
- **S3 — Discovery.** The Mac advertises `_sparepane._tcp` with Bonjour while the host runs; the tablet finds it with
  Android NSD (no typing IP addresses). The QR (S4) also carries the host's LAN address/port as a fallback.
- **S4 — Pairing by QR.** User chose "QR con la cámara": "La tablet escanea un QR que muestra la Mac." The Mac shows a
  QR encoding `sparepane://pair?v=4&h=<LAN IPv4>&p=<port>&n=<host name>&k=<base64url host static public key,
  65-byte uncompressed P-256>&s=<base64url 32-byte one-time pairing secret>`. The secret is single-use and expires
  after 5 minutes. Over USB the Mac app delivers the same URI through adb (`am start` with the URI as data), so a
  tablet plugged in by USB is paired without scanning. QR decoding on the tablet uses ZXing core (Apache-2.0), vendored
  at a pinned version with a recorded SHA-256 (the tablet has no Google services). Camera permission is requested
  only when the user taps "Pair".
- **S5 — Secure channel (protocol v4), same on USB and Wi-Fi.** Replaces the v3 session token. All integers
  big-endian. Each side has a long-term P-256 identity key (Mac: Keychain; tablet: app-private storage).
  - C→H: ASCII `SPNE`, u16 version=4, u16 width, u16 height, u8 mode (0 = paired, 1 = pairing), 65 B client
    ephemeral public key `ce`, 65 B client static public key `cs`.
  - H→C: ASCII `SPNE`, u16 version=4, 65 B host ephemeral public key `he`.
  - `th` = SHA-256 of all bytes above in order. `ikm` = ECDH(ce,he) ‖ ECDH(cs,he) ‖ ECDH(ce,hs) [‖ pairing secret in
    mode 1], where `hs` is the host static key (pinned by the client from S4). `okm` = HKDF-SHA256(salt = th,
    ikm, info = "sparepane v4", 128 bytes) → k_c2h (32) ‖ k_h2c (32) ‖ kc_c (32) ‖ kc_h (32).
  - C→H: HMAC-SHA256(kc_c, th). The host accepts only if `cs` is a paired client (mode 0) or mode 1 with a valid,
    unused, unexpired pairing secret (then it stores `cs` as paired and burns the secret). Otherwise it closes the
    connection without sending anything else.
  - H→C: HMAC-SHA256(kc_h, th). The client accepts only if it verifies (proves the host holds the pinned `hs`).
  - Then every message in both directions is a record: u32 length, AES-256-GCM ciphertext+tag, nonce = 4-byte
    direction constant (`C2H\0` / `H2C\0`) ‖ u64 record counter starting at 0; a failed tag or a counter gap closes
    the connection. Record plaintext = the existing v3 packets (host hello with stream size, video, cursor position,
    cursor image, touch, keyframe request) unchanged.
  - Constant-time comparisons; bounded reads; the v3 hello deadline, pending-slot eviction, refcounted fd lifecycle,
    "unauthenticated peers get nothing and never replace the current client" all still hold.
  - Both sides check their implementation against shared test vectors (fixed keys → expected th, okm, HMACs, first
    record bytes) produced once on the Mac and replayed on Android.
- **S6 — Network exposure.** The USB listener stays on 127.0.0.1. The Wi-Fi listener binds only to the Mac's LAN
  interfaces (never to all interfaces including VPN/tunnels unless needed), accepts only S5 handshakes, and only runs
  while Wi-Fi mode is enabled in the app. One client at a time; an authenticated connection replaces the previous one;
  USB preferred over Wi-Fi when both are present.
- **S7 — Mac menu bar app.** User chose "Sí, junto con Wi-Fi (recomendado)": "Muestra el código de emparejamiento, el
  modo (USB/Wi-Fi), el estado; los permisos quedan en Sparepane.app." A menu bar icon with: start/stop, current mode
  (USB / Wi-Fi / waiting), connected tablet, fps and latency stats, "Pair a tablet…" showing the QR, list/remove paired
  tablets, launch at login (optional toggle). It watches adb for a plugged tablet and sets up USB automatically
  (adb reverse, install/update the APK, open the app with the pairing URI when not yet paired). Screen Recording and
  Accessibility are granted to Sparepane.app. It is built from this repo into `Sparepane.app` by a script; it is
  signed with a stable identity so permissions survive rebuilds (Apple Development certificate from the user's Apple
  ID, or a local self-signed code-signing certificate). `run.sh` and the CLI host keep working for diagnostics and
  self-tests.
- **S8 — Docs.** README explains both modes, pairing, the app, permissions, the trust model (who can connect over
  Wi-Fi and why), and limits (2.4 GHz Wi-Fi latency on this tablet).

## Tasks

| ID | Specs | Route | Commit |
|----|-------|-------|--------|
| T1 | S5 S6 (host side): v4 handshake + record layer, identity key in Keychain, paired-client store, pairing secrets, test vectors; USB path switched from token to v4 | gentle-ai-worker; Risk: item 2; own commit + verify + native review | 3e53fc7, fix 01f56d0 (both natively approved) |
| T2 | S5 (tablet side): v4 handshake + records with T1's vectors, identity + pinned host store, pairing URI intake (`am start` data / later QR) | gentle-ai-worker after T1, parallel with T3; Risk: item 2 | e92e9a0, hardening 682a7e5 (both natively approved) |
| T3 | S7: menu bar app (app mode of the host binary, `Sparepane.app` bundle script, signing, adb watcher, QR display, status, paired list) | gentle-ai-worker after T1, parallel with T2 | 2858dec (real-tablet run and signing pending) |
| T4 | S1 S2 S3 S4 S6: Wi-Fi listener + Bonjour on the Mac, NSD discovery + automatic USB/Wi-Fi + QR scanning (ZXing pinned) on the tablet | gentle-ai-worker after T2+T3; Risk: items 2, 5 | |
| T5 | S8 + end-to-end on the device over USB and Wi-Fi, latency numbers | inline / worker | |

## Log

- **L1** (user, verbatim): "Quiero que se pueda usar a traves de usb o wifi"
- **L2** Context: tablet on Wi-Fi 2.4 GHz (2422 MHz, RSSI −44, link 72 Mbps), same /24 LAN as the Mac; 5 GHz support of
  the SM-T535 unknown. No Google services on the tablet (LineageOS) → no ML Kit QR. No code-signing identity on the Mac
  (`security find-identity -v -p codesigning` → 0). Xcode 27.2.
- **L4** T1 verify B1: host confirm sent before pairing commit -> fixed in 01f56d0 (commit before confirm; RED/GREEN race, store failure, full list; pair_race_probe). T2 verify: no blockers; exported pairing intake let any tablet app re-pin -> 682a7e5 moves intake to a DUMP-protected PairingReceiverActivity + PairingInbox; secret hashed/wiped; identity scalar check; stricter link parsing; Mac name truncation. T3: menu bar app 2858dec tested with fake adb only. Whole-range native review exceeded the reviewer budget -> reviewed per commit via detached worktrees: 3e53fc7, e92e9a0, 01f56d0, 682a7e5 all approved. Open advisories (fold into T4/T5): StreamClient pairing state machine untested; expiry branch races with a new link (hash/failure clobber); pairedName stale after identity regeneration; PairingInbox wall-clock TTL and silent drop; superseded pending secret not wiped; pre-hello EOF no longer reported in mode 0; run.sh hint when --pair is needed; selftest random ports may collide; non-ASCII host names in the link (percent-encoding); stop() window between claim and commit; PROTOCOL record bound wording vs host send path. User chose signing: "Apple ID en Xcode (recomendado)". The Apple Development certificate existed but was invalid: only the expired WWDR G1 intermediate (2023) was installed; the user imported Apple WWDR G3 (downloaded from apple.com, issuer Apple Root CA, valid to 2030) through Keychain Access (direct keychain writes are blocked by the safety policy; double-click import failed with -25294). Now `security find-identity -v -p codesigning` → 1 valid identity (Apple Development, team 97U6244VN3). Build the signed app after T4.
- **L3** (user, verbatim answers): repo: "Clonar sparepane en ~/dev/sparepane (recomendado)"; Mac app: "Sí, junto con
  Wi-Fi (recomendado)"; mode: "Automático (recomendado)"; pairing: "QR con la cámara". Earlier context (verbatim):
  "se puede generar una app nativa para mi mac que haga esto? la tablet necesita si o si tener depuracion usb?"
