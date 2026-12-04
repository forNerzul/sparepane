#!/usr/bin/env bash
# Builds a signed APK without Gradle, using only the Android SDK build tools.
# Signing: the stable release key release/sparepane-release.p12 when present (password from $SPAREPANE_KEYSTORE_PASS or the macOS
# Keychain item with service dev.sparepane.android-release; create both once with ./make-release-key.sh); otherwise the local debug
# key, with a warning. $SPAREPANE_KEYSTORE overrides the keystore path; SPAREPANE_DEBUG_KEY=1 forces the debug key.
# Usage: ./build.sh            -> build/sparepane.apk
#        ./build.sh install    -> build and `adb install -r` on the connected device
set -euo pipefail

cd "$(dirname "$0")"

SDK="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
BUILD_TOOLS="$SDK/build-tools/36.0.0"
# One APK for the SM-T535 tablet (Android 11, API 30) and current phones (Android 16, API 36): minSdk 30, and target/compile the
# newest platform installed (so new-platform behaviour is what the app is built and tested against).
API="$(ls "$SDK/platforms" | sed -n 's/^android-\([0-9][0-9]*\)$/\1/p' | sort -n | tail -1)"
[ -n "$API" ] || { echo "no Android platform under $SDK/platforms" >&2; exit 1; }
[ "$API" -ge 30 ] || { echo "need Android platform 30 or newer, found android-$API" >&2; exit 1; }
PLATFORM_JAR="$SDK/platforms/android-$API/android.jar"
export JAVA_HOME="${JAVA_HOME:-$(brew --prefix openjdk)}"
JAVA_BIN="$JAVA_HOME/bin"

# Vendored ZXing core (QR decoding): pinned, verified against libs/SHA256SUMS before every build; nothing is downloaded.
(cd libs && shasum -a 256 -c SHA256SUMS >/dev/null) || { echo "libs/ checksum mismatch: refusing to build with the vendored jar" >&2; exit 1; }
ZXING="libs/zxing-core-3.5.4.jar"

OUT=build
KEYSTORE="$OUT/debug.keystore"
rm -rf "$OUT/gen" "$OUT/classes" "$OUT/dex" "$OUT"/*.apk "$OUT/res.zip"
mkdir -p "$OUT/gen" "$OUT/classes" "$OUT/dex"

echo "1/6 Compiling resources"
"$BUILD_TOOLS/aapt2" compile --dir res -o "$OUT/res.zip"

echo "2/6 Linking resources and manifest (generates R.java)"
"$BUILD_TOOLS/aapt2" link "$OUT/res.zip" \
    -I "$PLATFORM_JAR" \
    --manifest AndroidManifest.xml \
    --min-sdk-version 30 --target-sdk-version "$API" \
    --java "$OUT/gen" \
    -o "$OUT/unsigned.apk"

echo "3/6 Compiling Java"
"$JAVA_BIN/javac" --release 11 -nowarn \
    -classpath "$PLATFORM_JAR:$ZXING" \
    -d "$OUT/classes" \
    $(find src "$OUT/gen" -name '*.java')

echo "4/6 Converting to DEX"
"$BUILD_TOOLS/d8" --release --min-api 30 \
    --lib "$PLATFORM_JAR" \
    --output "$OUT/dex" \
    "$ZXING" \
    $(find "$OUT/classes" -name '*.class')
(cd "$OUT/dex" && zip -q -u ../unsigned.apk classes.dex)

echo "5/6 Aligning"
"$BUILD_TOOLS/zipalign" -f -p 4 "$OUT/unsigned.apk" "$OUT/aligned.apk"

RELEASE_KS="${SPAREPANE_KEYSTORE:-release/sparepane-release.p12}"
KEYCHAIN_SERVICE="dev.sparepane.android-release"
if [ "${SPAREPANE_DEBUG_KEY:-}" != "1" ] && [ -f "$RELEASE_KS" ]; then
    SIGN_PASS="${SPAREPANE_KEYSTORE_PASS:-}"
    if [ -z "$SIGN_PASS" ] && command -v security >/dev/null 2>&1; then
        SIGN_PASS="$(security find-generic-password -s "$KEYCHAIN_SERVICE" -w 2>/dev/null || true)"   # read-only
    fi
    [ -n "$SIGN_PASS" ] || { echo "release keystore $RELEASE_KS exists but no password: set SPAREPANE_KEYSTORE_PASS or the Keychain item $KEYCHAIN_SERVICE" >&2; exit 1; }
    echo "6/6 Signing (release key $RELEASE_KS)"
    SPAREPANE_SIGN_PASS="$SIGN_PASS" "$BUILD_TOOLS/apksigner" sign --ks "$RELEASE_KS" --ks-pass env:SPAREPANE_SIGN_PASS \
        --out "$OUT/sparepane.apk" "$OUT/aligned.apk"
    SIGNING="release key"
else
    echo "WARNING: signing with the local DEBUG key (release key not used: SPAREPANE_DEBUG_KEY=1, or no keystore at $RELEASE_KS). Run ./make-release-key.sh once for a stable key;" >&2
    echo "         an APK signed with a different key cannot update the installed app (uninstall it first)." >&2
    echo "6/6 Signing (local debug key)"
    if [ ! -f "$KEYSTORE" ]; then
        "$JAVA_BIN/keytool" -genkeypair -keystore "$KEYSTORE" -storepass android -keypass android \
            -alias debug -keyalg RSA -keysize 2048 -validity 10000 \
            -dname "CN=Sparepane Debug" >/dev/null 2>&1
    fi
    "$BUILD_TOOLS/apksigner" sign --ks "$KEYSTORE" --ks-pass pass:android \
        --out "$OUT/sparepane.apk" "$OUT/aligned.apk"
    SIGNING="debug key"
fi
rm -f "$OUT/unsigned.apk" "$OUT/aligned.apk" "$OUT/sparepane.apk.idsig"

echo "APK: $OUT/sparepane.apk (platform android-$API, signed with the $SIGNING)"

if [ "${1:-}" = "install" ]; then
    "$SDK/platform-tools/adb" install -r "$OUT/sparepane.apk"
fi
