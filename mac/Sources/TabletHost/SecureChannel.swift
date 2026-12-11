import Foundation
import CryptoKit

/// Protocol v5 secure channel (S5; v5 adds the panel's physical size to the client hello; the key schedule is still "v4"). All integers big-endian. Only CryptoKit primitives; nothing custom.
/// Wire format and trust model: docs/PROTOCOL.md. Shared test vectors: docs/protocol-v4-vectors.json.
enum V4 {
    static let magic: [UInt8] = Array("SPNE".utf8)
    static let version: UInt16 = 5
    static let pointSize = 65                       // uncompressed P-256 point (0x04 ‖ X ‖ Y)
    static let clientHelloSize = 4 + 2 + 2 + 2 + 1 + 65 + 65 + 2 + 2   // 145
    static let hostHelloSize = 4 + 2 + 65                      // 71
    static let confirmSize = 32
    static let tagSize = 16
    static let maxHostRecord = 16 << 20             // largest ciphertext+tag the host will ever send
    static let maxClientRecord = 1024               // largest ciphertext+tag the host accepts (input packets are 1..8 bytes)
    static let info = Array("sparepane v4".utf8)
    static let c2hDirection: [UInt8] = Array("C2H".utf8) + [0]
    static let h2cDirection: [UInt8] = Array("H2C".utf8) + [0]
    static let modePaired: UInt8 = 0
    static let modePairing: UInt8 = 1

    typealias PrivateKey = P256.KeyAgreement.PrivateKey
    typealias PublicKey = P256.KeyAgreement.PublicKey

    // MARK: hellos

    static func clientHello(width: UInt16, height: UInt16, mode: UInt8, ce: Data, cs: Data, widthMM10: UInt16 = 0, heightMM10: UInt16 = 0) -> Data {
        var d = Data(magic)
        d.append(u16: version); d.append(u16: width); d.append(u16: height); d.append(mode)
        d.append(ce); d.append(cs); d.append(u16: widthMM10); d.append(u16: heightMM10)
        return d
    }

    static func hostHello(he: Data) -> Data {
        var d = Data(magic); d.append(u16: version); d.append(he); return d
    }

    struct ClientHello {
        let width: UInt16, height: UInt16, mode: UInt8
        let widthMM10: UInt16, heightMM10: UInt16   // physical panel size in tenths of a mm, landscape; 0 = unknown
        let ce: PublicKey, cs: PublicKey
        let csBytes: Data
    }

    enum HelloError: String, Error {
        case badLength = "bad hello length", badMagic = "bad magic", badVersion = "unsupported version"
        case badMode = "bad mode", badKey = "invalid public key"
    }

    static func parseClientHello(_ b: [UInt8]) -> Result<ClientHello, HelloError> {
        guard b.count == clientHelloSize else { return .failure(.badLength) }
        guard Array(b[0..<4]) == magic else { return .failure(.badMagic) }
        guard (UInt16(b[4]) << 8 | UInt16(b[5])) == version else { return .failure(.badVersion) }
        let mode = b[10]
        guard mode == modePaired || mode == modePairing else { return .failure(.badMode) }
        let ceB = Data(b[11..<76]), csB = Data(b[76..<141])
        guard let ce = try? PublicKey(x963Representation: ceB), let cs = try? PublicKey(x963Representation: csB) else { return .failure(.badKey) }
        return .success(ClientHello(width: UInt16(b[6]) << 8 | UInt16(b[7]), height: UInt16(b[8]) << 8 | UInt16(b[9]), mode: mode, widthMM10: UInt16(b[141]) << 8 | UInt16(b[142]), heightMM10: UInt16(b[143]) << 8 | UInt16(b[144]), ce: ce, cs: cs, csBytes: csB))
    }

    // MARK: key schedule

    /// th = SHA-256(client hello ‖ host hello)
    static func transcript(clientHello: Data, hostHello: Data) -> Data {
        Data(SHA256.hash(data: clientHello + hostHello))
    }

    struct Keys {
        let okm: Data
        var c2h: Data { Data(okm[okm.startIndex..<okm.startIndex + 32]) }
        var h2c: Data { Data(okm[okm.startIndex + 32..<okm.startIndex + 64]) }
        var kcC: Data { Data(okm[okm.startIndex + 64..<okm.startIndex + 96]) }
        var kcH: Data { Data(okm[okm.startIndex + 96..<okm.startIndex + 128]) }
    }

    private static func raw(_ s: SharedSecret) -> Data { s.withUnsafeBytes { Data($0) } }

    /// ikm = ECDH(ce,he) ‖ ECDH(cs,he) ‖ ECDH(ce,hs) [‖ pairing secret in mode 1]
    static func ikm(ceHe: Data, csHe: Data, ceHs: Data, secret: Data?) -> Data {
        ceHe + csHe + ceHs + (secret ?? Data())
    }

    static func keys(ikm: Data, th: Data) -> Keys {
        let k = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: ikm), salt: th, info: Data(info), outputByteCount: 128)
        return Keys(okm: k.withUnsafeBytes { Data($0) })
    }

    static func hostIkm(he: PrivateKey, hs: PrivateKey, ce: PublicKey, cs: PublicKey, secret: Data?) throws -> Data {
        ikm(ceHe: raw(try he.sharedSecretFromKeyAgreement(with: ce)), csHe: raw(try he.sharedSecretFromKeyAgreement(with: cs)),
            ceHs: raw(try hs.sharedSecretFromKeyAgreement(with: ce)), secret: secret)
    }

    /// Client side of the same computation (tests, vectors).
    static func clientIkm(ce: PrivateKey, cs: PrivateKey, he: PublicKey, hs: PublicKey, secret: Data?) throws -> Data {
        ikm(ceHe: raw(try ce.sharedSecretFromKeyAgreement(with: he)), csHe: raw(try cs.sharedSecretFromKeyAgreement(with: he)),
            ceHs: raw(try ce.sharedSecretFromKeyAgreement(with: hs)), secret: secret)
    }

    static func confirm(key: Data, th: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: th, using: SymmetricKey(data: key)))
    }

    /// Constant-time (CryptoKit) verification of a confirm value.
    static func confirmValid(_ given: Data, key: Data, th: Data) -> Bool {
        given.count == confirmSize && HMAC<SHA256>.isValidAuthenticationCode(given, authenticating: th, using: SymmetricKey(data: key))
    }

    // MARK: records

    /// One direction of the record layer. nonce = 4-byte direction constant ‖ u64 counter (never sent: both sides count).
    struct RecordCipher {
        private let aesKey: SymmetricKey
        let direction: [UInt8]
        private(set) var counter: UInt64 = 0
        init(key: Data, direction: [UInt8]) { aesKey = SymmetricKey(data: key); self.direction = direction }

        private func nonce(_ c: UInt64) -> AES.GCM.Nonce? {
            var d = Data(direction); d.append(u64: c); return try? AES.GCM.Nonce(data: d)
        }

        /// Returns ciphertext ‖ tag and advances the counter.
        mutating func seal(_ plain: Data) -> Data? {
            guard counter != UInt64.max, let n = nonce(counter), let box = try? AES.GCM.seal(plain, using: aesKey, nonce: n) else { return nil }
            counter += 1
            return box.ciphertext + box.tag
        }

        /// Verifies and decrypts the next record; on any failure the counter does not advance and nil is returned.
        mutating func open(_ ctTag: Data) -> Data? {
            guard counter != UInt64.max, ctTag.count >= V4.tagSize, let n = nonce(counter) else { return nil }
            let ct = ctTag.prefix(ctTag.count - V4.tagSize), tag = ctTag.suffix(V4.tagSize)
            guard let box = try? AES.GCM.SealedBox(nonce: n, ciphertext: ct, tag: tag), let plain = try? AES.GCM.open(box, using: aesKey) else { return nil }
            counter += 1
            return plain
        }

        /// u32 length ‖ ciphertext ‖ tag
        mutating func sealWire(_ plain: Data) -> Data? {
            guard let ct = seal(plain) else { return nil }
            var d = Data(capacity: 4 + ct.count); d.append(u32: UInt32(ct.count)); d.append(ct); return d
        }
    }
}

/// Everything the host needs to authenticate peers (S5): its identity, who is paired, and live pairing secrets.
final class HostAuth {
    let identity: HostIdentity
    let paired: PairedStore
    let secrets: PairingSecrets
    init(identity: HostIdentity, paired: PairedStore, secrets: PairingSecrets) {
        self.identity = identity; self.paired = paired; self.secrets = secrets
    }
}

/// Host side of one v4 handshake. No I/O: the server feeds it the bytes it read and writes what it returns.
final class HostHandshake {
    enum Reject: String, Error {
        case hello = "bad hello", noPairingSecret = "pairing requested but no pairing secret is active"
        case badConfirm = "wrong confirm (or wrong pairing secret)", notPaired = "client is not paired"
        case internalError = "internal error", pairingRaced = "pairing secret already used or expired", pairingStore = "could not store the paired client"
    }

    struct Established {
        let width: UInt16, height: UInt16, mode: UInt8
        let widthMM10: UInt16, heightMM10: UInt16
        let clientKey: Data
        fileprivate let hostConfirm: Data   // released only by commit(): never write it before the commit succeeded
        let send: V4.RecordCipher       // host -> client
        let recv: V4.RecordCipher       // client -> host
        fileprivate let pairingSecret: Data?
    }

    private let auth: HostAuth
    private let he: V4.PrivateKey
    private var hello: V4.ClientHello?
    private var th = Data()

    init(auth: HostAuth, ephemeral: V4.PrivateKey = V4.PrivateKey()) { self.auth = auth; self.he = ephemeral }

    /// Validates the client hello; returns the host hello to send. Nothing else is sent to the peer until the client confirm verifies.
    func begin(clientHello bytes: [UInt8]) -> Result<Data, Reject> {
        switch V4.parseClientHello(bytes) {
        case .failure: return .failure(.hello)
        case .success(let h):
            hello = h
            let hh = V4.hostHello(he: he.publicKey.x963Representation)
            th = V4.transcript(clientHello: Data(bytes), hostHello: hh)
            return .success(hh)
        }
    }

    /// Verifies the client confirm and the authorization (S5). On success returns the record ciphers; the host confirm is released only by `commit`.
    func finish(confirm: [UInt8]) -> Result<Established, Reject> {
        guard let h = hello else { return .failure(.internalError) }
        let given = Data(confirm)
        func establish(_ k: V4.Keys, _ secret: Data?) -> Established {
            Established(width: h.width, height: h.height, mode: h.mode, widthMM10: h.widthMM10, heightMM10: h.heightMM10, clientKey: h.csBytes,
                        hostConfirm: V4.confirm(key: k.kcH, th: th),
                        send: V4.RecordCipher(key: k.h2c, direction: V4.h2cDirection),
                        recv: V4.RecordCipher(key: k.c2h, direction: V4.c2hDirection), pairingSecret: secret)
        }
        do {
            if h.mode == V4.modePaired {
                let k = V4.keys(ikm: try V4.hostIkm(he: he, hs: auth.identity.key, ce: h.ce, cs: h.cs, secret: nil), th: th)
                let okConfirm = V4.confirmValid(given, key: k.kcC, th: th)
                let known = auth.paired.contains(h.csBytes)
                guard okConfirm else { return .failure(.badConfirm) }
                guard known else { return .failure(.notPaired) }
                return .success(establish(k, nil))
            }
            let candidates = auth.secrets.candidates()
            guard !candidates.isEmpty else { return .failure(.noPairingSecret) }
            var match: (V4.Keys, Data)?
            for s in candidates {   // try every candidate, no early exit
                let k = V4.keys(ikm: try V4.hostIkm(he: he, hs: auth.identity.key, ce: h.ce, cs: h.cs, secret: s), th: th)
                if V4.confirmValid(given, key: k.kcC, th: th) && match == nil { match = (k, s) }
            }
            guard let (k, s) = match else { return .failure(.badConfirm) }
            return .success(establish(k, s))
        } catch { return .failure(.internalError) }
    }

    /// Authorization commit (S5). Mode 1: burns the pairing secret and stores the client key, atomically w.r.t. other connections using
    /// the same secret; mode 0: nothing to commit. Returns the host confirm to write: it exists only after the commit succeeded, so a
    /// connection whose commit failed (secret raced/expired, store full or unwritable) never gets one. The server calls this once the
    /// connection is verified live, and writes nothing else to the peer on failure.
    func commit(_ est: Established, label: String) -> Result<Data, Reject> {
        if let s = est.pairingSecret {
            guard auth.secrets.consume(s) else { return .failure(.pairingRaced) }
            do { _ = try auth.paired.add(key: est.clientKey, label: label, now: Date()) } catch { return .failure(.pairingStore) }
        }
        return .success(est.hostConfirm)
    }
}
