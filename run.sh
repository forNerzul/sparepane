#!/usr/bin/env bash
# Starts the tablet as an extra Mac display over USB.
#
#   ./run.sh            build what is missing, connect, start host (in Ghostty) and tablet app (no pairing secret)
#   ./run.sh --rebuild  also rebuild and reinstall the Android app
#   ./run.sh --pair     also request a one-time pairing secret (5 min) and hand it to the app as the `pairing_uri` string
#                       extra of `am start` (needed once per tablet; options can be combined)
#
# The pairing secret exists only with --pair. It travels through a 0600 file and an intent *extra* (intent data is logged by
# ActivityTaskManager, extras are not); it is never printed or written to the host log.
#
# The Mac host runs in its own Ghostty window because macOS grants Screen Recording and
# Accessibility to the app that launches it (see README). Close that window or press
# Ctrl-C in it to stop: the virtual display disappears and the USB tunnel is removed.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
PORT=7070
PACKAGE=dev.tablet.display
TERMINAL_APP="${TD_TERMINAL_APP:-Ghostty}"
ADB="${ADB:-$(command -v adb || echo "$HOME/Library/Android/sdk/platform-tools/adb")}"
HOST_BIN="$HERE/mac/.build/release/TabletHost"
LOG="${TMPDIR:-/tmp}/sparepane-host.log"

say() { printf '[run] %s\n' "$*"; }
die() { printf '[run] error: %s\n' "$*" >&2; exit 1; }

REBUILD=0; PAIR=0
for arg in "$@"; do
    case "$arg" in
        --rebuild) REBUILD=1 ;;
        --pair) PAIR=1 ;;
        *) die "unknown option '$arg' (usage: ./run.sh [--rebuild] [--pair])" ;;
    esac
done

# 1. Tablet connected over USB with debugging allowed.
[ -x "$ADB" ] || die "adb not found (install Android platform-tools)"
state="$("$ADB" get-state 2>/dev/null || true)"
[ "$state" = "device" ] || die "no tablet over USB (adb state: '${state:-none}'). Connect it and allow USB debugging."

# 2. Refuse to start a second host: the port is the host's identity.
if lsof -nP -iTCP:$PORT -sTCP:LISTEN >/dev/null 2>&1; then
    die "something already listens on 127.0.0.1:$PORT (another host running?). Stop it first."
fi

# 3. Build the Mac host (incremental; quick when nothing changed).
say "building Mac host"
(cd "$HERE/mac" && swift build -c release 2>&1 | tail -1)
[ -x "$HOST_BIN" ] || die "host build failed"

# 4. Install the tablet app when missing or asked to.
if [ "$REBUILD" = 1 ] || [ -z "$("$ADB" shell pm path "$PACKAGE" 2>/dev/null)" ]; then
    say "building and installing tablet app"
    "$HERE/android/build.sh" install
fi

# 5. Pairing (protocol v4, S4/S5): only with --pair. The host keeps a long-term identity key in the Keychain and, with TD_PAIR=1,
#    issues a single-use pairing secret (valid 5 minutes). It writes the pairing URI to a private 0600 file instead of its terminal,
#    so the secret never lands in $LOG; this script hands the URI to the app and deletes the file. Nothing secret is printed.
PAIR_FILE="$(mktemp "${TMPDIR:-/tmp}/sparepane-pair.XXXXXX")"
chmod 600 "$PAIR_FILE"
trap 'rm -f "$PAIR_FILE"' EXIT
PAIR_ENV=":"
[ "$PAIR" = 1 ] && PAIR_ENV="export TD_PAIR=1 TD_PAIR_FILE='$PAIR_FILE'"
LAUNCHER="$(mktemp "${TMPDIR:-/tmp}/sparepane-launch.XXXXXX")"
chmod 600 "$LAUNCHER"
cat > "$LAUNCHER" <<EOF
#!/bin/sh
rm -f "$LAUNCHER"
$PAIR_ENV
cleanup() { "$ADB" reverse --remove tcp:$PORT >/dev/null 2>&1; }
trap cleanup EXIT INT TERM
echo "Sparepane host. Ctrl-C or close this window to stop."
"$HOST_BIN" 2>&1 | tee "$LOG"
EOF
chmod 700 "$LAUNCHER"

# 6. USB tunnel: the app's 127.0.0.1:$PORT on the tablet reaches the host's loopback port.
"$ADB" reverse tcp:$PORT tcp:$PORT >/dev/null

# 7. Start the host in its own terminal window and wait until it listens.
say "starting host in $TERMINAL_APP (log: $LOG)"
open -na "$TERMINAL_APP" --args -e "$LAUNCHER"
for _ in $(seq 1 40); do
    lsof -nP -iTCP:$PORT -sTCP:LISTEN >/dev/null 2>&1 && break
    sleep 0.25
done
lsof -nP -iTCP:$PORT -sTCP:LISTEN >/dev/null 2>&1 \
    || die "host did not start; see $LOG and the $TERMINAL_APP window (permissions?)"

# 8. Wake the tablet and open the app (with --pair: the pairing URI as the `pairing_uri` string extra of the protected PairingReceiverActivity; an already paired app ignores
#    a spare secret). The app streams only while visible, so the screen must be on and unlocked before it starts.
"$ADB" shell input keyevent KEYCODE_WAKEUP >/dev/null 2>&1 || true
"$ADB" shell wm dismiss-keyguard >/dev/null 2>&1 || true
sleep 0.5
if [ "$PAIR" = 1 ]; then
    for _ in $(seq 1 20); do [ -s "$PAIR_FILE" ] && break; sleep 0.25; done
    [ -s "$PAIR_FILE" ] || die "host did not produce a pairing URI; see $LOG"
    URI="$(cat "$PAIR_FILE")"
    case "$URI" in 'sparepane://pair?v=4&'*) ;; *) die "unexpected pairing URI from the host" ;; esac
    # One argument for the device shell: the URI is base64url / percent-encoded text, so only '&' needs the single quotes.
    "$ADB" shell am start -n "$PACKAGE/.PairingReceiverActivity" --es pairing_uri "'$URI'" >/dev/null
    rm -f "$PAIR_FILE"
else
    "$ADB" shell am start -n "$PACKAGE/.MainActivity" >/dev/null
    say "no pairing code was sent. A tablet that is not paired with this Mac yet needs ./run.sh --pair (or the QR from the menu bar app)"
fi
say "streaming. Arrange the display in System Settings -> Displays if needed."
