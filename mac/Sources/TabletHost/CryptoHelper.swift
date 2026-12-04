import Foundation
import CryptoKit

/// TD_CRYPTO_HELPER=1: a stdin/stdout line-protocol helper for mac/tests/server_probe.py, which has no P-256/AES-GCM library
/// (the python `cryptography` package is not installed). Not used by the host. Hex in, hex out; one reply per line.
///   keygen                        -> <priv> <pub x963>
///   ecdh <priv> <pub x963>        -> <32-byte shared secret> | ERR
///   seal <key> <nonce12> <plain>  -> <ciphertext‖tag> | ERR
///   open <key> <nonce12> <ct‖tag> -> <plain> | ERR
/// The probe does SHA-256 / HMAC / HKDF itself with the Python standard library (an independent implementation).
func runCryptoHelper() -> Never {
    while let line = readLine() {
        let f = line.split(separator: " ").map(String.init)
        var out = "ERR"
        do {
            switch f.first {
            case "keygen":
                let k = P256.KeyAgreement.PrivateKey()
                out = hexString(k.rawRepresentation) + " " + hexString(k.publicKey.x963Representation)
            case "ecdh" where f.count == 3:
                let k = try P256.KeyAgreement.PrivateKey(rawRepresentation: hexData(f[1]) ?? Data())
                let p = try P256.KeyAgreement.PublicKey(x963Representation: hexData(f[2]) ?? Data())
                out = try k.sharedSecretFromKeyAgreement(with: p).withUnsafeBytes { hexString(Data($0)) }
            case "seal" where f.count == 4:
                let box = try AES.GCM.seal(hexData(f[3]) ?? Data(), using: SymmetricKey(data: hexData(f[1]) ?? Data()), nonce: try AES.GCM.Nonce(data: hexData(f[2]) ?? Data()))
                out = hexString(box.ciphertext + box.tag)
            case "open" where f.count == 4:
                let d = hexData(f[3]) ?? Data()
                let box = try AES.GCM.SealedBox(nonce: try AES.GCM.Nonce(data: hexData(f[2]) ?? Data()), ciphertext: d.prefix(max(0, d.count - 16)), tag: d.suffix(16))
                out = hexString(try AES.GCM.open(box, using: SymmetricKey(data: hexData(f[1]) ?? Data())))
            default: break
            }
        } catch { out = "ERR" }
        print(out)
    }
    exit(0)
}
