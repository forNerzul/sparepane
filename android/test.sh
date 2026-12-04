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

D=src/dev/tablet/display
"$JAVA_BIN/javac" --release 11 -nowarn -d "$OUT" \
    $D/V4.java $D/PairingUri.java $D/PairingStore.java $D/PairingInbox.java test/dev/tablet/display/V4Test.java
"$JAVA_BIN/java" -cp "$OUT" dev.tablet.display.V4Test ../docs/protocol-v4-vectors.json
