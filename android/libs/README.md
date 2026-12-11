# Vendored libraries

Only one third-party dependency: **ZXing core**, used to decode the pairing QR code on the tablet (the tablet has no Google
services, so no ML Kit / Play Services barcode scanner). Decoding code: `src/dev/tablet/display/QrDecoder.java`.

| | |
|---|---|
| Artifact | `com.google.zxing:core:3.5.4` (ZXing "core" module, pure Java, no native code, no Android dependency) |
| File | `zxing-core-3.5.4.jar` (610 364 bytes) |
| Source | https://repo1.maven.org/maven2/com/google/zxing/core/3.5.4/core-3.5.4.jar (Maven Central, downloaded 2026-12-04) |
| Upstream | https://github.com/zxing/zxing, tag `zxing-3.5.4` (jar manifest `Bundle-SCM`) |
| SHA-256 | `71de5d89341b5fcf5dd89da7f44e84d825d0e084cdf3ec77c9abe26b0f0ceb13` |
| SHA-1 | `955fcd6bcd0723ddfb8ee6ed502d5fdf0e9676a9` (equals the `core-3.5.4.jar.sha1` that Maven Central publishes next to it) |
| License | Apache License 2.0 (https://www.apache.org/licenses/LICENSE-2.0) |
| Bytecode | Java 8 (class version 52), dexed into the APK by `build.sh` (d8) |

Maven Central publishes only a SHA-1 for this artifact (the `.sha256` URL is a 404), so the SHA-256 above was computed locally on
the downloaded file and the SHA-1 compared with the published one. `SHA256SUMS` holds the pinned SHA-256; `build.sh` and `test.sh`
verify it before every use and refuse to continue on a mismatch.

## Updating

1. Download the new `core-<version>.jar` from Maven Central into an empty directory; compare its SHA-1 with the published `.sha1`.
2. Replace the jar here, run `shasum -a 256 zxing-core-<version>.jar > SHA256SUMS`, update this file (version, URL, SHA-256, SHA-1,
   size) and the `ZXING=` / `libs/` paths in `build.sh` and `test.sh`.
3. `android/test.sh` (decodes the Mac-rendered QR fixture), then `android/build.sh`.

Nothing here is fetched at build time: the build never touches the network.
