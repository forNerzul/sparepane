#!/usr/bin/env bash
# Creates the stable release signing key for the Sparepane Android app (run once, by hand):
#   - keystore  android/release/sparepane-release.p12  (gitignored; RSA 3072, 30 years, subject "CN=Sparepane", no personal data)
#   - password  random, stored in the macOS Keychain item with service dev.sparepane.android-release (read by build.sh)
# Refuses to overwrite an existing keystore or Keychain item: losing the key means every device must uninstall the app once.
# Back the keystore AND the Keychain password up somewhere safe. Usage: ./make-release-key.sh
set -euo pipefail

cd "$(dirname "$0")"
export JAVA_HOME="${JAVA_HOME:-$(brew --prefix openjdk)}"
KS="release/sparepane-release.p12"
SERVICE="dev.sparepane.android-release"

[ ! -e "$KS" ] || { echo "$KS already exists: not touching it" >&2; exit 1; }
if security find-generic-password -s "$SERVICE" >/dev/null 2>&1; then
    echo "Keychain item $SERVICE already exists: not touching it (delete it by hand if you really want a new key)" >&2
    exit 1
fi

mkdir -p release
chmod 700 release
PASS="$(openssl rand -hex 24)"
export SPAREPANE_NEW_PASS="$PASS"
"$JAVA_HOME/bin/keytool" -genkeypair -keystore "$KS" -storetype PKCS12 \
    -storepass:env SPAREPANE_NEW_PASS -keypass:env SPAREPANE_NEW_PASS \
    -alias sparepane -keyalg RSA -keysize 3072 -sigalg SHA256withRSA -validity 10950 \
    -dname "CN=Sparepane" >/dev/null
chmod 600 "$KS"
# `security -i` reads the command from stdin, so the password never shows up in a process list.
if ! printf 'add-generic-password -s %s -a sparepane -w %s\n' "$SERVICE" "$PASS" | security -i >/dev/null; then
    echo "could not store the password in the Keychain. Remove $KS by hand and run this again." >&2
    exit 1
fi
unset SPAREPANE_NEW_PASS PASS
echo "Created $KS and Keychain item $SERVICE."
echo "Install the new build once after uninstalling any copy signed with the debug key (signature mismatch)."
