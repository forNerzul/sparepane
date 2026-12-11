# Sparepane: real physical size and selectable HiDPI

Follow-up to `odd/tasks/devices-polish.md` (S2: per-client display size). Audit on an Amazon Fire HD 8 (2022, KFRAWI, panel
800x1280, 213 density, ~189 ppi, ~172x108 mm): the stream is 1:1 1280x800, but the Mac assumes a 10.1" panel and HiDPI is automatic only.

## Specs

- **S1 — Real physical size.** User: "Quiero que incluyas esas sugerencias." (suggestion: the virtual display's physical size must
  match the tablet instead of the 217.5 mm per 1280 points estimate). User chose "Protocolo v5 con dpi en el hello (recomendado)":
  "Funciona por USB y por Wi-Fi. Hay que reinstalar la app en la tablet (el .app ya lleva el APK), y una tablet vieja con un Mac
  nuevo no se conectan entre sí." The client hello becomes protocol v5 and carries the panel's physical size (from Android xdpi/ydpi,
  landscape); the host uses it for `sizeInMillimeters`; unknown or implausible values fall back to the current estimate.
- **S2 — Selectable HiDPI.** Menu bar setting HiDPI "Auto / Sí / No" (Auto = current rule: HiDPI only when the panel's long side
  exceeds 1920; No = always 1:1). User chose for "Sí": "Tamaño de MacBook (~860×538 pt) — recomendado": "Calculado con los dpi
  reales, así un punto mide lo mismo que en tu Mac. Renderiza al doble y escala al panel." (~127 points per inch; the stream stays at
  most the panel size). Remembered across launches; the CLI host takes it from an env var.
- **S3 — Live change.** User chose "Reconectar la tablet al instante": "Corta y reconecta solo: hay un parpadeo de uno o dos
  segundos y las ventanas se reacomodan." Changing the HiDPI setting while a tablet is connected reconnects it with the new mode.

## Tasks

| ID | Specs | Route | Commit |
|----|-------|-------|--------|
| T1 | S1 — protocol v5 hello with physical size (Mac parse, Android send, vectors, probes, PROTOCOL.md). Risk: item 3 (wire contract), item 2 (authenticated handshake) | gentle-ai-worker (context backstop), own commit | (this commit) |
| T2 | S1 S2 — planner modes (auto/on/off, MacBook point density), real mm on the virtual display, self-tests | gentle-ai-worker (context backstop) | |
| T3 | S2 S3 — menu HiDPI submenu (EN/ES), persisted setting, env for CLI, live reconnect; README | gentle-ai-worker (context backstop) | |

## Log

- **L1** (user, verbatim): "Identifica modelo de la tablet que tengo conectada al ordenador. Identifica la resolución de su pantalla. Dime si mi app Sparepane esta utilizando la resolución adecuada para esa tablet." then "Quiero que incluyas esas sugerencias."
- **L2** First attempt was made in the old copy `~/dev/tablet/tablet-display`; the running app is this repo's `Sparepane.app`. User chose "En la app real (/Users/sergio/dev/sparepane)"; the old-copy changes were discarded.
- **L3** T1 (worker, verified by parent): hello v5 = 145 bytes, mm10 at 141..144, HKDF info still "sparepane v4"; SELFTEST OK; verify_vectors FAILS 0; android/test.sh V4Test 181/0, state 94/94, QR 17/17; android/build.sh OK. Live probes not run (the user's Sparepane.app is running).
- **L4** T2+T3 (worker; Mac only, not committed): `DisplayPlanner.plan(panel:mode:)` with `HiDPIMode` auto/on/off (old `plan(panelWidth:panelHeight:)` = auto, unknown mm); `DisplayPlan.widthMM/heightMM` drive `sizeInMillimeters` (real mm, else 217.5 mm per 1280 logical points of the auto layout). RED: self-tests added first, `swift build -c release` failed ("DisplayPlanner has no member estimatedSizeMM"); GREEN after implementation. Two first-run FAILs were my own expectations (estimate must be mode independent; even(round(511.36)) = 510), fixed in the tests. `swift build -c release` OK; `TD_SELFTEST=1 .build/release/TabletHost` -> SELFTEST OK. Menu: HiDPI submenu (Auto/On/Off, ES Auto/Sí/No), key `hidpiMode`, `TD_HIDPI` override without saving; `TD_APP_DUMP_MENU=1 TD_IDENTITY_MEMORY=1 TD_APP_NO_ADB=1 TD_HIDPI=on --app` (host not started) shows `[x] Sí`; `TD_HIDPI=bad` -> warning + Auto. Live change: `HostRuntime.setHiDPIMode` -> `StreamPipeline.setHiDPIMode` (pipeline queue), rebuild + `server.dropCurrent()` only when a client is connected and the plan changes. Android reconnects by itself: `StreamClient.run()` loops while `running` (StreamClient.java:191), sleeps 300 ms after a session (:202) and calls `tryEndpoints()` again; the new host hello size is read at :447. Not run live (user's Sparepane.app is running): the display rebuild and the drop on a real tablet.
- **L5** Parent: setHiDPIMode changed to drop-only (reconnect rebuilds under Server.panelLock, no encoder swap under a live client); SELFTEST OK; menu dump verified by worker (TD_HIDPI=on -> [x] Sí, bad -> warning + Auto). Live reconnect on device pending.
- **L6** Delivered: 8482588 (T2+T3), dfd9b4e (versionCode 4). Built Sparepane.app, installed to /Applications (replaced Dec 4 build); tablet auto-updated to versionCode 4 and logs physical 172.8x107.5 mm. Saved hidpiMode=on. Pending: user taps Iniciar, then device check of On (expect 860x538 HiDPI), Off/Auto (1280x800) and live reconnect. Session closed by user ("Terminamos por hoy").
