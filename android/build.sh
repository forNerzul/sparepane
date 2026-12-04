#!/usr/bin/env bash
# Builds a signed debug APK without Gradle, using only the Android SDK build tools.
# Usage: ./build.sh            -> build/sparepane.apk
#        ./build.sh install    -> build and `adb install -r` on the connected device
set -euo pipefail

cd "$(dirname "$0")"

SDK="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
BUILD_TOOLS="$SDK/build-tools/36.0.0"
PLATFORM_JAR="$SDK/platforms/android-30/android.jar"   # device runs Android 11 (API 30)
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
    --min-sdk-version 30 --target-sdk-version 30 \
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

echo "6/6 Signing (local debug key)"
if [ ! -f "$KEYSTORE" ]; then
    "$JAVA_BIN/keytool" -genkeypair -keystore "$KEYSTORE" -storepass android -keypass android \
        -alias debug -keyalg RSA -keysize 2048 -validity 10000 \
        -dname "CN=Sparepane Debug" >/dev/null 2>&1
fi
"$BUILD_TOOLS/apksigner" sign --ks "$KEYSTORE" --ks-pass pass:android \
    --out "$OUT/sparepane.apk" "$OUT/aligned.apk"
rm -f "$OUT/unsigned.apk" "$OUT/aligned.apk" "$OUT/sparepane.apk.idsig"

echo "APK: $OUT/sparepane.apk"

if [ "${1:-}" = "install" ]; then
    "$SDK/platform-tools/adb" install -r "$OUT/sparepane.apk"
fi
