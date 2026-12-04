#!/usr/bin/env bash
# Builds build/Sparepane.app (the menu bar app) from this repo.
#
#   ./build-app.sh              release build, bundle the tablet APK (built with ../android/build.sh), sign, verify
#   ./build-app.sh --no-apk     skip the APK: the app then cannot install the tablet app by itself
#   SPAREPANE_APK=/path/x.apk   bundle this APK instead of building one
#   SPAREPANE_SIGN_IDENTITY="Apple Development: Name (TEAMID)"   sign with this identity (default: ad-hoc)
#
# Why the APK is bundled (and not built at run time): the app must work from /Applications without the repo, the Android SDK
# or a JDK; the version and SHA-256 of the bundled APK are recorded next to it and drive "install if missing or older".
#
# SIGNING. macOS ties Screen Recording, Accessibility and Keychain access to the app's code signature. Ad-hoc signatures
# ("-") change with every build, so macOS asks again for all three after each rebuild. A stable identity avoids that. Two ways:
#   1. Apple Development certificate (free Apple ID): Xcode -> Settings -> Accounts -> add your Apple ID -> select the team ->
#      Manage Certificates... -> "+" -> Apple Development. Then:  security find-identity -v -p codesigning
#   2. Self-signed: Keychain Access -> Certificate Assistant -> Create a Certificate... -> Name "Sparepane Dev",
#      Identity Type "Self Signed Root", Certificate Type "Code Signing" -> Create. Then trust it for code signing.
# Then:  SPAREPANE_SIGN_IDENTITY="Sparepane Dev" ./build-app.sh
# This script never creates certificates and never touches your keychain.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
APP="$HERE/build/Sparepane.app"
BUNDLE_ID="dev.sparepane.mac"
IDENTITY="${SPAREPANE_SIGN_IDENTITY:--}"
WITH_APK=1
[ "${1:-}" = "--no-apk" ] && WITH_APK=0

say() { printf '[build-app] %s\n' "$*"; }
die() { printf '[build-app] error: %s\n' "$*" >&2; exit 1; }

say "building the host (release)"
(cd "$HERE" && swift build -c release 2>&1 | tail -2)
BIN="$HERE/.build/release/TabletHost"
[ -x "$BIN" ] || die "host build failed"

# Tablet APK: built from the repo unless one is given. Never changes anything on a tablet.
APK=""
if [ "$WITH_APK" = 1 ]; then
    if [ -n "${SPAREPANE_APK:-}" ]; then
        APK="$SPAREPANE_APK"
    else
        say "building the tablet APK (android/build.sh)"
        "$ROOT/android/build.sh" >/dev/null || die "APK build failed (use --no-apk to skip, or SPAREPANE_APK=<file>)"
        APK="$ROOT/android/build/sparepane.apk"
    fi
    [ -f "$APK" ] || die "APK not found: $APK"
fi

say "assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Sparepane"
VERSION="0.1.0"
BUILD="$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo dev)"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleLocalizations</key><array><string>en</string><string>es</string></array>
    <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
    <key>CFBundleName</key><string>Sparepane</string>
    <key>CFBundleDisplayName</key><string>Sparepane</string>
    <key>CFBundleExecutable</key><string>Sparepane</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$BUILD</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>NSScreenCaptureUsageDescription</key><string>Sparepane captures its own virtual display to show it on your tablet. It never captures your other displays.</string>
</dict>
</plist>
PLIST

# Permission prompt texts (Info.plist strings) in English and Spanish. The menu/window/alert texts live in the binary
# (Sources/TabletHost/Localization.swift), so they need nothing here.
for lang in en es; do
    mkdir -p "$APP/Contents/Resources/$lang.lproj"
    cp "$HERE/Resources/$lang.lproj/InfoPlist.strings" "$APP/Contents/Resources/$lang.lproj/InfoPlist.strings"
done

if [ -n "$APK" ]; then
    cp "$APK" "$APP/Contents/Resources/sparepane.apk"
    VC="$(sed -n 's/.*android:versionCode="\([0-9]*\)".*/\1/p' "$ROOT/android/AndroidManifest.xml" | head -1)"
    [ -n "$VC" ] || die "cannot read versionCode from android/AndroidManifest.xml"
    printf 'versionCode=%s\n' "$VC" > "$APP/Contents/Resources/sparepane.apk.info"
    say "bundled APK (versionCode $VC)"
else
    say "no APK bundled"
fi

if [ "$IDENTITY" = "-" ]; then
    printf '[build-app] WARNING: signing AD-HOC. macOS will ask for Screen Recording, Accessibility and Keychain access again after\n'
    printf '[build-app] every rebuild. For a stable identity see the header of this script (Apple Development certificate or a\n'
    printf '[build-app] self-signed code-signing certificate), then set SPAREPANE_SIGN_IDENTITY.\n'
else
    say "signing with identity: $IDENTITY"
fi
codesign --force --sign "$IDENTITY" --identifier "$BUNDLE_ID" "$APP" || die "codesign failed (identity '$IDENTITY' not found? see: security find-identity -v -p codesigning)"
codesign --verify --strict "$APP" || die "signature verification failed"
say "signature: $(codesign -dv "$APP" 2>&1 | grep -E '^(Signature|Authority=)' | head -2 | tr '\n' ' ')"
say "done: $APP"
say "run:  open '$APP'   (menu bar icon, no Dock icon). Grant Screen Recording and Accessibility to Sparepane when asked."
