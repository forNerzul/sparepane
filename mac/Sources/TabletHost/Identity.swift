import Foundation
import CryptoKit
import Security

/// Constant-time equality of two byte strings (length is not secret here).
func ctEqual(_ a: Data, _ b: Data) -> Bool {
    guard a.count == b.count else { return false }
    var diff: UInt8 = 0
    for (x, y) in zip(a, b) { diff |= x ^ y }
    return diff == 0
}

func base64url(_ d: Data) -> String {
    d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
}

func base64urlDecode(_ s: String) -> Data? {
    var t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    while t.count % 4 != 0 { t += "=" }
    return Data(base64Encoded: t)
}

func hexString(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }

func hexData(_ s: String) -> Data? {
    guard s.count % 2 == 0 else { return nil }
    var out = Data(); var it = s.makeIterator()
    while let a = it.next(), let b = it.next() {
        guard let v = UInt8(String([a, b]), radix: 16) else { return nil }
        out.append(v)
    }
    return out
}

/// A small persistent secret/blob. The real implementation is one Keychain generic-password item.
protocol BlobStore: AnyObject {
    func read() throws -> Data?          // nil = never written; any other failure throws (callers fail closed)
    func write(_ data: Data) throws
}

final class MemoryBlobStore: BlobStore {
    var data: Data?
    func read() throws -> Data? { data }
    func write(_ d: Data) throws { data = d }
}

struct KeychainError: Error, CustomStringConvertible {
    let op: String, status: OSStatus
    var description: String { "keychain \(op) failed: \((SecCopyErrorMessageString(status, nil) as String?) ?? "OSStatus \(status)")" }
}

/// One generic-password item (service, account) in the user's login Keychain.
final class KeychainBlobStore: BlobStore {
    static let defaultService = "dev.sparepane.host"
    let service: String, account: String
    init(service: String = KeychainBlobStore.defaultService, account: String) { self.service = service; self.account = account }

    private var query: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account]
    }

    func read() throws -> Data? {
        var q = query
        q[kSecReturnData] = true; q[kSecMatchLimit] = kSecMatchLimitOne
        var out: CFTypeRef?
        let st = SecItemCopyMatching(q as CFDictionary, &out)
        if st == errSecItemNotFound { return nil }
        guard st == errSecSuccess, let d = out as? Data else { throw KeychainError(op: "read", status: st) }
        return d
    }

    func write(_ data: Data) throws {
        let st = SecItemUpdate(query as CFDictionary, [kSecValueData: data] as CFDictionary)
        if st == errSecSuccess { return }
        guard st == errSecItemNotFound else { throw KeychainError(op: "update", status: st) }
        var add = query
        add[kSecValueData] = data
        add[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly   // never synced or migrated to another device
        add[kSecAttrLabel] = "Sparepane \(account)"
        let a = SecItemAdd(add as CFDictionary, nil)
        guard a == errSecSuccess else { throw KeychainError(op: "add", status: a) }
    }

    /// Removes the item (used by the self-test on its own throwaway service; never called for the real one).
    func delete() { SecItemDelete(query as CFDictionary) }
}

/// The host's long-term P-256 identity (S5): created on first run, then loaded. A stored value that does not parse is an error
/// (never silently replaced: that would unpair every tablet).
struct HostIdentity {
    let key: P256.KeyAgreement.PrivateKey
    var publicKey: Data { key.publicKey.x963Representation }

    static func loadOrCreate(_ store: BlobStore) throws -> HostIdentity {
        if let d = try store.read() {
            guard let k = try? P256.KeyAgreement.PrivateKey(rawRepresentation: d) else {
                throw NSError(domain: "HostIdentity", code: 1, userInfo: [NSLocalizedDescriptionKey: "stored host identity key is unreadable; not replacing it"])
            }
            return HostIdentity(key: k)
        }
        let k = P256.KeyAgreement.PrivateKey()
        try store.write(k.rawRepresentation)
        return HostIdentity(key: k)
    }
}

struct PairedClient: Codable, Equatable {
    var label: String
    var key: String       // base64url, 65-byte uncompressed P-256 public key
    var paired: String    // ISO-8601 first-paired date
}

/// Paired tablets (client static public keys). Persisted as JSON in a BlobStore (the Keychain in the real host: integrity matters).
final class PairedStore {
    static let maxClients = 16
    private struct File: Codable { var version: Int; var clients: [PairedClient] }
    private let blob: BlobStore
    private let lock = NSLock()
    private var clients: [PairedClient]
    private var keys: [Data]

    init(_ blob: BlobStore) throws {
        self.blob = blob
        if let d = try blob.read() {
            let f = try JSONDecoder().decode(File.self, from: d)
            var ks: [Data] = []
            for c in f.clients {
                guard let k = base64urlDecode(c.key), k.count == V4.pointSize else {
                    throw NSError(domain: "PairedStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "paired-client list is corrupt; not overwriting it"])
                }
                ks.append(k)
            }
            clients = f.clients; keys = ks
        } else { clients = []; keys = [] }
    }

    var list: [PairedClient] { lock.lock(); defer { lock.unlock() }; return clients }

    func contains(_ key: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        var found = false
        for k in keys where ctEqual(k, key) { found = true }   // no early exit
        return found
    }

    /// Adds a client (no-op returning false if already paired). Throws when the key is malformed, the list is full or
    /// persisting fails; on failure the in-memory list is unchanged.
    @discardableResult
    func add(key: Data, label: String, now: Date) throws -> Bool {
        guard key.count == V4.pointSize, (try? P256.KeyAgreement.PublicKey(x963Representation: key)) != nil else {
            throw NSError(domain: "PairedStore", code: 2, userInfo: [NSLocalizedDescriptionKey: "invalid client key"])
        }
        lock.lock(); defer { lock.unlock() }
        if keys.contains(where: { ctEqual($0, key) }) { return false }
        guard clients.count < PairedStore.maxClients else {
            throw NSError(domain: "PairedStore", code: 3, userInfo: [NSLocalizedDescriptionKey: "too many paired tablets (max \(PairedStore.maxClients)); remove one first"])
        }
        var next = clients
        next.append(PairedClient(label: String(label.prefix(64)), key: base64url(key), paired: ISO8601DateFormatter().string(from: now)))
        try persist(next)
        clients = next; keys.append(key)
        return true
    }

    @discardableResult
    func remove(key: Data) throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let i = keys.firstIndex(where: { ctEqual($0, key) }) else { return false }
        var next = clients; next.remove(at: i)
        try persist(next)
        clients = next; keys.remove(at: i)
        return true
    }

    private func persist(_ c: [PairedClient]) throws {
        try blob.write(try JSONEncoder().encode(File(version: 1, clients: c)))
    }
}

/// Single-use pairing secrets (S4/S5): 32 random bytes, 5-minute expiry, memory only.
final class PairingSecrets {
    static let lifetime: TimeInterval = 300
    static let maxActive = 8
    private let lock = NSLock()
    private var items: [(secret: Data, expires: Date)] = []
    private let clock: () -> Date
    init(clock: @escaping () -> Date = Date.init) { self.clock = clock }

    func issue() -> Data {
        let s = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        lock.lock(); defer { lock.unlock() }
        prune()
        if items.count >= PairingSecrets.maxActive { items.removeFirst() }
        items.append((s, clock().addingTimeInterval(PairingSecrets.lifetime)))
        return s
    }

    /// Unused, unexpired secrets (a mode-1 handshake is tried against each).
    func candidates() -> [Data] { lock.lock(); defer { lock.unlock() }; prune(); return items.map { $0.secret } }

    /// Burns `secret` if it is still valid. Exactly one caller can win a given secret.
    func consume(_ secret: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        prune()
        var idx: Int?
        for (i, it) in items.enumerated() where ctEqual(it.secret, secret) { idx = i }
        guard let i = idx else { return false }
        items.remove(at: i)
        return true
    }

    private func prune() { let now = clock(); items.removeAll { $0.expires <= now } }
}

enum PairingURI {
    /// The tablet accepts a name of at most 64 bytes once decoded.
    static let maxNameBytes = 64

    /// The longest prefix of `s` (whole characters) whose UTF-8 encoding is at most `maxBytes` bytes.
    static func truncatedUTF8(_ s: String, maxBytes: Int) -> String {
        var out = "", used = 0
        for ch in s {
            let n = String(ch).utf8.count
            if used + n > maxBytes { break }
            out.append(ch); used += n
        }
        return out
    }

    /// sparepane://pair?v=4&h=<host>&p=<port>&n=<name>&k=<host key>&s=<secret> (S4)
    static func make(host: String, port: UInt16, name: String, hostKey: Data, secret: Data) -> String {
        // Strict: only ASCII unreserved characters stay literal (CharacterSet.alphanumerics also contains non-ASCII letters, and
        // relying on addingPercentEncoding to encode them anyway is Foundation behavior, not a contract). Everything else is %XX of UTF-8.
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let n = truncatedUTF8(name, maxBytes: maxNameBytes).addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        return "sparepane://pair?v=4&h=\(host)&p=\(port)&n=\(n)&k=\(base64url(hostKey))&s=\(base64url(secret))"
    }
}
