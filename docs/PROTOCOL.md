# Sparepane wire protocol

Protocol **v4** (the secure channel, spec S5 of `odd/tasks/wifi-menubar.md`) carries the **v3 packets** (video, cursor, touch,
keyframe request: `docs/DEVELOPMENT.md` S5/S10) unchanged as the plaintext of encrypted records. The same bytes travel over USB
(`adb reverse` to `127.0.0.1:7070`) and, later, Wi-Fi. All integers are big-endian. Test vectors: `docs/protocol-v4-vectors.json`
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

1. **C→H hello (141 bytes):** `"SPNE"`, u16 version = 4, u16 width, u16 height (tablet panel pixels), u8 mode
   (0 = paired, 1 = pairing), 65 B `ce`, 65 B `cs`.
2. **H→C hello (71 bytes):** `"SPNE"`, u16 version = 4, 65 B `he`. It is sent only after the client hello parsed (magic, version,
   mode 0/1, both points valid); this is all an unauthenticated peer can ever receive.
3. `th = SHA-256(client hello ‖ host hello)` (all 212 bytes, in order).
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
- Limits: the host accepts client records of 17 to 1024 bytes (ciphertext + tag) and sends records of at most 16 MiB including the tag (`length ≤ 16 777 216`); a client
  should apply its own bound before allocating. A failed tag, a bad length, an unknown or ill-formed packet closes that connection
  (only that one). The counter must never wrap: at 2^64 − 1 the connection is closed.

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
- **Who can deliver a pairing link:** adb on a USB-authorized Mac (the shell user holds DUMP, and the user authorized that Mac's key on the
  tablet), or the user scanning the QR on the Mac with the tablet's camera. Other apps on the tablet cannot: the receiver is
  permission-protected and `MainActivity` ignores links. This matters because a link names the host key to trust and the secret that
  admits the tablet; a link from an attacker would pin the attacker's key (and, once the tablet honours `h`/`p`, point it anywhere).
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

`TD_PAIR=1` (+ `TD_PAIR_FILE=<path>`), `TD_KEYCHAIN_SERVICE=<name>`, `TD_IDENTITY_MEMORY=1` (ephemeral identity, for the probe),
`TD_GEN_V4_VECTORS=1` (prints `docs/protocol-v4-vectors.json`), `TD_CRYPTO_HELPER=1` (line-protocol crypto helper used by
`mac/tests/server_probe.py`, which has no P-256/AES-GCM library available), `TD_SELFTEST=1`.
