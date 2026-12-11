# Sparepane wire protocol

Protocol **v5** (the secure channel introduced in v4; v5 adds the panel's physical size to the client hello; the secure channel, spec S5 of `odd/tasks/wifi-menubar.md`) carries the **v3 packets** (video, cursor, touch,
keyframe request: `docs/DEVELOPMENT.md` S5/S10) unchanged as the plaintext of encrypted records. The same bytes travel over USB
(`adb reverse` to `127.0.0.1:7070`) and over Wi-Fi (see Transports). All integers are big-endian. Test vectors: `docs/protocol-v4-vectors.json`
(replayed by the tablet; independently re-derived by `mac/tests/verify_vectors.py`).

## Keys

| Key | Where | Use |
|-----|-------|-----|
| `hs` | Mac host, long-term P-256, login Keychain | identity; its public key is pinned by the tablet at pairing |
| `cs` | tablet, long-term P-256, app-private storage | identity; its public key is stored by the host at pairing |
| `he`, `ce` | fresh per connection (host / client) | forward secrecy |
| pairing secret | 32 random bytes, in the pairing URI only | authorizes *one* new `cs` |

Public keys are 65-byte uncompressed P-256 points (`04 ‖ X ‖ Y`); the receiver must reject points not on the curve.
Private keys are used only through ECDH. Primitives are the platform's (CryptoKit on the Mac): P-256 ECDH, HKDF-SHA256,
HMAC-SHA256, AES-256-GCM, SHA-256.

## Handshake

1. **C→H hello (145 bytes):** `"SPNE"`, u16 version = 5, u16 width, u16 height (tablet panel pixels), u8 mode
   (0 = paired, 1 = pairing), 65 B `ce`, 65 B `cs` (bytes 76..140), u16 `widthMM10`, u16 `heightMM10` (bytes 141..144): the panel's
   physical size in tenths of a millimetre, landscape (width = the long side), from the tablet's real xdpi/ydpi; 0 = unknown. The
   host uses a size only if both values are within 100..20000 (10 mm to 2 m) and otherwise ignores both. A v4 hello (141 bytes, version 4) is
   rejected like any other unsupported version, and a v4 host's hello (version 4) is rejected by a v5 tablet: Mac and tablet must be updated together.
   The HKDF info string stays `"sparepane v4"` (and the code namespaces `V4`): the whole hello, version and physical size included, is in
   the transcript, so the version is already authenticated and the key schedule did not change.
2. **H→C hello (71 bytes):** `"SPNE"`, u16 version = 5, 65 B `he`. It is sent only after the client hello parsed (magic, version,
   mode 0/1, both points valid); this is all an unauthenticated peer can ever receive.
3. `th = SHA-256(client hello ‖ host hello)` (all 216 bytes, in order).
4. `ikm = ECDH(ce,he) ‖ ECDH(cs,he) ‖ ECDH(ce,hs)` (each the 32-byte X coordinate), followed by the 32-byte pairing secret in mode 1.
   The client uses `ce, cs` private and the pinned `hs` public; the host uses `he, hs` private.
5. `okm = HKDF-SHA256(salt = th, ikm, info = "sparepane v4", L = 128)` = `k_c2h (32) ‖ k_h2c (32) ‖ kc_c (32) ‖ kc_h (32)`.
6. **C→H confirm (32 bytes):** `HMAC-SHA256(kc_c, th)`. The host verifies it in constant time and then authorizes:
   - mode 0: `cs` must be in the paired list;
   - mode 1: the confirm must verify under one of the host's currently valid pairing secrets (the host tries each active secret).
   Any failure: the host closes the connection and sends nothing else.
   **Commit (mode 1):** before anything else is sent, the host checks the connection is still live (not evicted, host not stopped), burns
   the secret (exactly one connection can win it) and stores `cs` in the paired list. If any of that fails (secret already used by a
   racing connection or expired, paired list full, Keychain write failed or denied, connection evicted), the host closes the connection
   **without sending the host confirm or anything else**. The secret is burned even if storing then fails: pair again with a new one.
7. **H→C confirm (32 bytes):** `HMAC-SHA256(kc_h, th)`, written only after step 6 and its commit succeeded (so a tablet that received it
   is guaranteed to be remembered by the host). The client accepts only if it verifies; that proves the host holds the pinned `hs` (and
   the pairing secret in mode 1). On failure the client closes.
8. The host makes the connection the current client (replacing a previous one) only after steps 6 and 7 are done.

The whole handshake (steps 1 to 6) must complete within **3 s** of the connection (hello deadline); the host holds at most 8
unauthenticated connections and evicts the oldest when a ninth arrives.

## Records

After the confirms, every message in both directions is one record:

```
u32 length          = length of ciphertext + tag (not counting these 4 bytes)
ciphertext ‖ tag    AES-256-GCM, 16-byte tag, no associated data
```

- Key: `k_c2h` for client→host, `k_h2c` for host→client. Nonce (12 bytes) = 4-byte direction constant `"C2H\0"` / `"H2C\0"` ‖ u64
  record counter, starting at 0 per direction and incremented per record. The counter is **not** sent: both sides count, so a
  dropped, replayed or reordered record fails the tag check.
- **One v3 packet per record** (plaintext). The first host record is the v3 hello `"TDSP"`, u16 3, u16 stream width, u16 stream
  height. Then video (types 1, 2), cursor position (3), cursor image (4). Client records: touch (type 10, exactly 8 bytes) and keyframe
  request (type 11, exactly 1 byte).
- **Stream size follows the client's panel.** The hello's u16 width/height are the client's panel in physical pixels (a portrait report
  is swapped to landscape; a side outside 320..8192 means the default 1280x800). After the client authenticated, and before it becomes
  the current client, the host builds its virtual display, capture and encoder for that panel and announces the resulting **stream
  size** in the v3 hello; the client scales the stream to its panel (touch is mapped per axis over the stream size). Rules (host,
  `DisplayPlanner`): sides are rounded down to even. A panel whose long side is at most 1920 gets a 1:1 display (logical = panel =
  stream; the 1280x800 tablet is unchanged). A denser panel gets a HiDPI display (logical = panel / 2, framebuffer = panel) and the
  stream is that framebuffer scaled to a long side of 1920 with the same aspect (2640x1080 -> logical 1320x540, stream 1920x786).
  The HiDPI setting (`HiDPIMode`: menu bar HiDPI Auto/On/Off, `TD_HIDPI=auto|on|off`) changes the rule: **auto** is the one above; **off**
  is always 1:1 (logical = panel); **on** is HiDPI at 127 points per inch: logical width = even(round(width_mm / 25.4 * 127)) clamped
  to 640..panel width, logical height by the panel aspect, framebuffer = 2x logical, stream = the panel capped to a long side of 1920
  (1280x800, 172x108 mm -> logical 860x538, framebuffer 1720x1076, stream 1280x800). The virtual display's physical size is the
  hello's real size (v5) or, when absent or implausible, the estimate 217.5 mm per 1280 logical points of the auto layout (height by
  aspect). Changing the mode while a client is connected rebuilds the display and drops the client; it reconnects and gets the new
  host hello size.
  The same plan keeps the existing display; a different one (tablet -> phone) rebuilds it, one client at a time. The pointer packets
  and the cursor image are in stream pixels too (the cursor image is scaled by stream pixels per display point).
- Limits: the host accepts client records of 17 to 1024 bytes (ciphertext + tag) and sends records of at most 16 MiB including the tag (`length ≤ 16 777 216`); a client
  should apply its own bound before allocating. A failed tag, a bad length, an unknown or ill-formed packet closes that connection
  (only that one). The counter must never wrap: at 2^64 − 1 the connection is closed.

## Transports (USB and Wi-Fi)

Both carry the identical v5 handshake and records; only the TCP endpoint differs.

**Mac listeners.** The USB listener is `127.0.0.1:7070` (reached through `adb reverse`) and always exists while the host runs. The
**Wi-Fi listener** exists only while "Allow Wi-Fi connections" is on (menu bar toggle, persisted; the CLI host: `TD_WIFI=1`). It is one
socket **per LAN IPv4 address, bound to that address** (never `INADDR_ANY`, never loopback), on the same port. LAN addresses are those
of `en*` and `bridge*` interfaces that are up and running with a **private/local** IPv4: RFC 1918 (10/8, 172.16/12, 192.168/16) or CGNAT
(100.64/10). A public address on such an interface is never bound, and link-local 169.254/16 is excluded (it only appears when DHCP failed,
so no tablet is there); tunnels and VPNs (`utun*`, `ipsec*`, `ppp*`, `gif*`, `stf*`), `awdl*`/`llw*`, `anpi*` and the like are never listened on. The set is
re-evaluated on every network path change and every 5 s; a listener whose address went away is closed and the connection that arrived
through it is cut (a connection accepted just before its address was removed cannot become current either); a removed listener's socket is closed before the call returns, so switching the option off and on again re-binds at once; switching the option off closes every Wi-Fi listener, stops the Bonjour advertisement and cuts any Wi-Fi client. A
Wi-Fi peer runs exactly the handshake above: the host hello is all an unauthenticated LAN peer can ever get, and the 8-connection
pending cap and 3 s deadline apply per transport (a flood on the LAN cannot evict a USB handshake).

**One client, USB preferred.** There is one current client. An authenticated connection replaces the previous one, except that a Wi-Fi
connection **never replaces a current USB client** (it is closed after its handshake); a USB client replaces a Wi-Fi one. The host
knows `currentTransport` (`usb` / `wifi`, which listener the current client came through) and shows it in the menu.

**Bonjour.** While the Wi-Fi listener runs the host registers `_sparepane._tcp` (dns_sd) on each LAN interface it listens on, port =
the Wi-Fi port, instance name = the Mac name. TXT: `v=4`; `fp` = lower-case hex SHA-256 of the 65-byte host key `hs` (64 characters);
`ip` = comma-separated LAN IPv4 list (whole addresses only, at most 255 bytes). A registration that fails is retried on the next evaluation (5 s). TXT is **not authenticated**: the tablet only uses `fp` to pick which advertisement to try for
the Mac it is paired with; trust still comes from the host confirm under the pinned `hs`. A forged advertisement can at most make the
tablet connect to the wrong endpoint, where it fails closed.

**Transport choice (tablet, automatic).** Order of attempts per round: (1) USB `127.0.0.1:7070`; (2) in pairing, the link's `h`/`p`
when the link was scanned (this goes first for a scanned QR, since it names the Wi-Fi address on purpose); (3) the Bonjour services
whose `fp` matches the pinned key (resolved address, then the TXT `ip` list, IPv4 unicast only, never loopback); (4) the `h`/`p`
stored at pairing (updated whenever a Wi-Fi session to the pinned host succeeds, since DHCP can change it). While on Wi-Fi the tablet
probes the USB endpoint (a bare connect) every 2.5 s; when it answers it leaves Wi-Fi and the next round takes USB. If a USB attempt
fails right after such a switch, probing pauses for 30 s so a flaky USB cannot make it bounce. While not streaming the tablet shows the
transport in a subdued line ("via USB", "via Wi-Fi", or what is being tried).

## QR pairing flow

1. The Mac app's "Pair a tablet…" window shows a QR of the pairing URI with the LAN address as `h` (the USB endpoint 127.0.0.1 when
   Wi-Fi is off), a 5-minute countdown, and the key fingerprint ("Mac key: XXXX XXXX …").
2. On the tablet "Pair with a Mac" asks for the camera permission **only then**, opens the in-app scanner (`ScanActivity`: not exported,
   no intent filter) and decodes frames with ZXing core (QR only). A text that is not a `sparepane://pair?` link is ignored; a link goes
   to `PairingInbox.offerScanned` (strict validation, memory only) and the scanner closes.
3. If the tablet is already paired with a **different** Mac, it first asks: it shows both names and key fingerprints (first 16 bytes of
   SHA-256(`hs`), groups of four hex digits) and replaces the pin only on "Replace". Re-scanning the same Mac needs no question.
4. The tablet connects (scanned link: its `h`/`p` first), runs the mode-1 handshake, stores `hs`, name and the link's LAN `h`/`p`, and
   from then on reconnects by itself in mode 0 (USB when plugged in, else Wi-Fi).

**Host name in the link.** `n` is the Mac name truncated to 64 UTF-8 bytes on a character boundary and then percent-encoded as strict
UTF-8: only `A-Z a-z 0-9 - . _ ~` stay literal, every other byte is `%XX` (upper-case hex), so the link is pure ASCII. The tablet
decodes UTF-8 and rejects invalid sequences, raw non-ASCII, controls, `#` and `?`.

## Pairing URI

```
sparepane://pair?v=4&h=<IPv4>&p=<port>&n=<name>&k=<hs, base64url>&s=<secret, base64url>
```

`k` is the 65-byte host key, `s` the 32-byte one-time secret (base64url without padding); `n` is the percent-encoded Mac name.
Over USB (`./run.sh --pair`, or the menu app) `h = 127.0.0.1`, `p = 7070`, delivered to the protected pairing component as a
**string extra**, not as intent data:
`adb shell am start -n dev.tablet.display/.PairingReceiverActivity --es pairing_uri '<uri>'` (intent data is logged by
ActivityTaskManager, extras are not).

**Who can deliver a link (tablet).** `MainActivity` is the launcher and therefore exported: any app can start it with any data or
extra, so it reads **no** pairing data or extras from its intent. The only entry for links from outside is
`PairingReceiverActivity` (no UI, no intent filter), declared with `android:permission="android.permission.DUMP"`. DUMP is
`signature|privileged|development`: the adb shell user holds it, ordinary apps are never granted it, so the system refuses
`startActivity` to that component for them (SecurityException). The receiver validates the link (`PairingUri`, strict), hands it to
the in-process `PairingInbox` (memory only, delivered once to `MainActivity`, dropped after 5 minutes), starts `MainActivity` without
any pairing data and finishes; the extra/data is removed from its intent after use. A recreated or Recents-relaunched receiver
ignores the original intent. The QR scanner (T4) is in-app and calls `PairingInbox.offer` directly. The tablet never logs the secret
and, once pairing ends, zeroes the raw secret and keeps only a SHA-256 of it to ignore a duplicate delivery of the same link; a
connection that is closed before the host's hello (adb reverse up, host not listening) is not a refusal: the link stays pending and
the tablet retries until it expires.

**Link validation (tablet).** Exact, case-sensitive `sparepane://pair?`; no fragment; each of `v h p n k s` at most once and no empty
or unknown pairs; `v` is exactly `4`; `h` is a dotted-quad unicast IPv4 (first octet 1 to 223, no leading zeros, so not `0.x.x.x`,
multicast, reserved or `255.255.255.255`); `p` is 1 to 65535 without leading zeros; `n` is percent-encoded UTF-8, at most 64 bytes
decoded (the Mac truncates the Mac name to 64 bytes on a character boundary), no control characters, `#` or `?`; `k` an on-curve
65-byte point; `s` 32 bytes, base64url without padding. The tablet's stored identity must satisfy public key = scalar·G, otherwise it
is regenerated (and the pin dropped).

`run.sh` requests a secret only with `--pair`. The secret is single use, expires 5 minutes after the host issued it, lives only in host
memory, and is printed only by `TD_PAIR=1` (or written 0600 to `TD_PAIR_FILE`). After pairing, the tablet connects in mode 0 and no
secret is needed.

## Trust model

- **Who can connect:** a peer that holds the private key of a paired `cs`, or, once, a peer that has the pairing secret
  (`hs` is a public key and is not a credential). Anyone else gets at most the 71-byte host hello (an ephemeral public key), no video, no
  cursor, and cannot inject input; an unauthenticated connection never replaces the current client.
- **The host proves itself** to the tablet by the H→C confirm, which needs `hs`. A man in the middle without `hs` cannot produce it,
  including during pairing, because the URI carries `hs` (an attacker who cannot see the URI cannot impersonate the host). In mode 1 the
  secret is also mixed into `ikm`, so a client without it cannot pass the host's check even though `cs` is arbitrary.
- **Who can connect over Wi-Fi:** the Wi-Fi listener is reachable by anyone on the same LAN, so it admits nothing by network position:
  only the S5 handshake decides. A LAN peer without a paired `cs` key or a live pairing secret gets the 71-byte host hello and is then
  closed; it cannot see or control anything, and never displaces the current client (and never a USB client). The pairing secret is
  shown only on the Mac screen (QR) or sent over adb, lives 5 minutes and works once, so being on the same Wi-Fi is not enough to pair.
  The user can remove the listener entirely by turning "Allow Wi-Fi connections" off.
- **What Wi-Fi adds to what is visible:** the Bonjour advertisement tells the LAN that a Sparepane host exists, its name, port, LAN
  addresses and the SHA-256 of its public key (all public information); an active LAN attacker can also deny service (connect floods
  fill only the Wi-Fi pending slots, forged advertisements point the tablet at a dead end) but not read or inject.
- **Who can deliver a pairing link:** adb on a USB-authorized Mac (the shell user holds DUMP, and the user authorized that Mac's key on the
  tablet), or the user scanning the QR on the Mac with the tablet's camera. Other apps on the tablet cannot: the receiver is
  permission-protected and `MainActivity` ignores links. This matters because a link names the host key to trust and the secret that
  admits the tablet; a link from an attacker would pin the attacker's key and point the tablet's Wi-Fi fallback anywhere. That is why a scanned link for a different Mac needs the user's confirmation on the tablet.
- **Pairing is only as private as the URI:** whoever sees the URI (QR on screen, `adb` command line) within its 5 minutes can pair
  once. That is the intended pairing action; unpair from the host's paired list.
- **Forward secrecy** from `ce`/`he` (the static keys alone do not decrypt past sessions). Replay of a recorded handshake fails: the
  host ephemeral key, hence `th`, changes.
- **Not hidden:** that a host is listening, the tablet size, traffic volume/timing, and the client's static public key (`cs` is sent in
  clear in the hello; it is not secret).
- **Limits:** no protection from malware running as the same macOS user (it can read the Keychain items after the user's approval);
  the host does not rate-limit failed handshakes beyond the 3 s deadline and the pending cap.

## Host storage (Mac)

- Identity `hs`: one login-Keychain generic-password item (service `dev.sparepane.host`, account `identity-p256`, the 32-byte private
  scalar), created on the first run. An unreadable stored value is an error, never replaced (that would unpair every tablet).
  **Protection actually applied:** the macOS legacy login keychain ignores `kSecAttrAccessible`, so the "after first unlock / this
  device only" attribute is *not* applied there (the code sets it, but it has no effect on this keychain). What protects the item is the
  legacy ACL: the creating app can read it silently, any other process needs the user's approval.
  **If the identity item is deleted** (or the keychain reset), the next run generates a new `hs`. Every tablet pinned the old key, so
  they all fail closed (the host confirm cannot verify under the old pin): each tablet must be paired again with a new URI.
- Paired tablets: one Keychain item (account `paired-clients`), JSON `{version, clients: [{label, key (base64url), paired (ISO-8601)}]}`,
  at most 16. A public key list is not secret, but its **integrity** decides who may inject input into the Mac; the Keychain item's (legacy) ACL
  makes another process ask the user before it can modify it, which a file under `~/Library/Application Support` could not.
  A read error (locked or denied Keychain) stops the host instead of starting with an empty or overwritten list.

## Diagnostics (host binary)

`TD_HIDPI=auto|on|off` (HiDPI mode of the virtual display; the menu bar app persists it and the variable overrides it without saving; invalid: warning and auto), `TD_WIFI=1` (CLI host only: enable the Wi-Fi listener + Bonjour; the menu bar app uses its toggle, `TD_WIFI=0/1` overrides it there), `TD_PAIR=1` (+ `TD_PAIR_FILE=<path>`, `TD_QR_PNG=<path>`: the pairing window's QR as a PNG, for decode tests), `TD_KEYCHAIN_SERVICE=<name>`, `TD_IDENTITY_MEMORY=1` (ephemeral identity, for the probe),
`TD_GEN_V4_VECTORS=1` (prints `docs/protocol-v4-vectors.json`), `TD_CRYPTO_HELPER=1` (line-protocol crypto helper used by
`mac/tests/server_probe.py`, which has no P-256/AES-GCM library available), `TD_SELFTEST=1`.
