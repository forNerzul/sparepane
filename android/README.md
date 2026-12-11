# Sparepane for Android

Java app built without Gradle (aapt2, javac, d8, zipalign, apksigner). One APK for the SM-T535 tablet (Android 11, API 30, 32-bit)
and current phones (Android 16, API 36): `minSdk 30`, `targetSdk`/`compileSdk` = the newest platform installed under the SDK.

- `./test.sh`: JVM self-tests (protocol, pairing state, QR, panel geometry). No device needed.
- `./build.sh`: builds `build/sparepane.apk`; `./build.sh install` also runs `adb install -r`.
- `./make-release-key.sh`: run once, by hand, to create the stable release key.

## Signing

`build.sh` signs with `release/sparepane-release.p12` when it exists (gitignored). The password comes from `$SPAREPANE_KEYSTORE_PASS`
or from the macOS Keychain item with service `dev.sparepane.android-release` (read-only lookup). Without the keystore it falls back
to the local debug key and prints a warning. `SPAREPANE_KEYSTORE=<path>` picks another keystore; `SPAREPANE_DEBUG_KEY=1` forces the
debug key.

**Switching from the debug key to the release key needs one uninstall** of the app on every device (the signatures differ, so Android
refuses the update: `INSTALL_FAILED_UPDATE_INCOMPATIBLE`). After that, builds signed with the release key update in place. Keep a backup of
the keystore and its password: a new key means another uninstall everywhere.

Google Play Protect may still ask "Install anyway" for a sideloaded app, even with a stable key.

## Screen

Landscape only, edge to edge with the system bars hidden (WindowInsetsController). The hello reports the whole physical panel in
landscape order (maximum window bounds, physical pixels); the video is drawn over all of it and touches map over the whole view, any
aspect ratio. A display cutout may cover a few video pixels; texts and buttons are padded clear of cutouts and bars.
Texts are in `res/values/strings.xml` (English) and `res/values-es/strings.xml` (Spanish); sizes are dp/sp (`values-sw600dp` for tablets).
