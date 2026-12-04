#!/usr/bin/env bash
# Plain-JVM self-test of the tablet's protocol v4 logic (no device, no Gradle): compiles the Android-independent classes
# and replays docs/protocol-v4-vectors.json plus the URI/store/record checks with the Mac's `java`.
# Usage: ./test.sh
set -euo pipefail

cd "$(dirname "$0")"
export JAVA_HOME="${JAVA_HOME:-$(brew --prefix openjdk)}"
JAVA_BIN="$JAVA_HOME/bin"

OUT="$(mktemp -d "${TMPDIR:-/tmp}/sparepane-test.XXXXXX")"
trap 'rm -rf "$OUT"' EXIT

# Vendored ZXing core (pinned, checksum-verified before every use; see libs/README.md).
(cd libs && shasum -a 256 -c SHA256SUMS >/dev/null) || { echo "libs/ checksum mismatch: refusing to use the vendored jar" >&2; exit 1; }
ZXING=libs/zxing-core-3.5.4.jar

D=src/dev/tablet/display
"$JAVA_BIN/javac" --release 11 -nowarn -classpath "$ZXING" -d "$OUT" \
    $D/V4.java $D/PairingUri.java $D/PairingStore.java $D/PairingInbox.java $D/ClientState.java $D/Fingerprint.java $D/TransportPolicy.java $D/QrDecoder.java $D/PanelGeometry.java \
    test/dev/tablet/display/PanelGeometryTest.java test/dev/tablet/display/V4Test.java test/dev/tablet/display/ClientStateTest.java test/dev/tablet/display/TransportTests.java test/dev/tablet/display/QrDecoderTest.java
"$JAVA_BIN/java" -cp "$OUT" dev.tablet.display.V4Test ../docs/protocol-v4-vectors.json
"$JAVA_BIN/java" -cp "$OUT:$ZXING" dev.tablet.display.ClientStateTest
"$JAVA_BIN/java" -cp "$OUT:$ZXING" dev.tablet.display.QrDecoderTest test/fixtures
