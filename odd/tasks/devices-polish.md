# Sparepane: device consent, phone support and visual polish

Follow-up to `odd/tasks/wifi-menubar.md`. The Mac app auto-installed the APK on the user's phone (Galaxy Z Flip5, SM-F731B,
Android 16, Google Play Protect), which blocked it. The user wants the phone supported too, plus icons and Spanish UI.

## Specs

- **S1 — Ask before touching a device.** The Mac app never installs, reverses or starts anything on an Android device the user has
  not approved. On first sight of a device (adb serial) the menu asks: "Se conectó <model>. ¿Usarlo como pantalla Sparepane?"
  (Usar / Ignorar), remembered per serial (changeable later from the menu: list of devices with Usar/Ignorar).
- **S2 — Phone support.** User chose "También el teléfono". The app must work on the Galaxy Z Flip5 (Android 16, 64-bit) as well as
  the SM-T535 tablet (Android 11, 32-bit) from one APK: minSdk 30, targetSdk/compileSdk current (35+), compliant with current
  Android requirements (exported flags, permissions, edge-to-edge/insets, foreground/background limits). Signed with a stable
  release key kept outside git (not the debug key) to reduce Play Protect warnings; Play Protect may still ask "Instalar de todos
  modos" for a sideloaded app — the README says so. The virtual display on the Mac takes each client's panel size from its hello
  (no fixed 1280x800), with a sensible scaled mode (HiDPI where the panel is dense) and an encoder/decoder size the device can decode.
- **S3 — Icons.** User chose style "Pantalla extra al lado (recomendado)": "Dos rectángulos: la pantalla de la Mac y una más chica
  al costado." Selected (verbatim): "Ícono de la app en la Mac", "Ícono de la barra de menú" ("que cambie según el estado
  (detenida / esperando / conectada)"), "Ícono de la app en la tablet". Mac app icon (.icns, all sizes), menu bar template icons
  per state, Android adaptive launcher icon. One source design (SVG) generates all of them by a script.
- **S4 — Texts and screens.** Selected: "Textos y pantallas" — "Menú y pantallas de la tablet en español y más prolijos (espera,
  emparejar, errores)." Localized Spanish (es) + English base on both Mac menu/windows and the Android app.

## Tasks

| ID | Specs | Route | Commit |
|----|-------|-------|--------|
| D1 | S1 + Spanish menu texts (S4, Mac) | gentle-ai-worker (parallel with D2) | |
| D2 | S3 icon design + generated assets (SVG source, previews for user approval, no wiring yet) | gentle-ai-worker (parallel with D1) | |
| D3 | S2 Android: targetSdk modernization, phone layout, release signing; S3 launcher icon; S4 Spanish tablet screens | gentle-ai-worker after D2 approval | |
| D4 | S2 Mac: per-client virtual display size; S3 app icon + menu bar state icons wiring | gentle-ai-worker after D1/D2 | |
| D5 | End-to-end on tablet and phone, README | inline / worker | |

## Log

- **L1** (user, verbatim): "necesito que mejores el tema del icono y ese tipo de cosas y también desde mi android android protect me bloqueó la aplicación de spare"
- **L2** Found: the device on USB was the user's phone SM-F731B (Android 16, Google Play services present), not the tablet; the menu
  bar app's USB automation tried to install the bundled APK on it and Play Protect blocked it. App stopped; no adb reverse left on
  the phone; app not installed there.
- **L3** (user, verbatim answers): devices "También el teléfono"; visual: "Ícono de la app en la Mac", "Ícono de la barra de menú",
  "Ícono de la app en la tablet", "Textos y pantallas"; style "Pantalla extra al lado (recomendado)".
