import Foundation
import Darwin
import CryptoKit
import Network
import dnssd

// T4/S3/S6: where the Wi-Fi listener may bind, and how the host announces itself. Pure selection logic first (covered by the
// self-test), then the getifaddrs / Bonjour / network-change plumbing.

struct LanAddress: Equatable { let name: String; let ip: String }

enum Lan {
    /// Interfaces that can be "the LAN": Wi-Fi/Ethernet (`en*`) and Internet-Sharing/Thunderbolt bridges (`bridge*`). Everything else
    /// (loopback, utun/ipsec/ppp/gif/stf tunnels and VPNs, awdl/llw peer-to-peer, anpi, ap, nan, vmenet...) is never listened on.
    static func isLanInterfaceName(_ name: String) -> Bool {
        func prefixed(_ p: String) -> Bool { name.hasPrefix(p) && !name.dropFirst(p.count).isEmpty && name.dropFirst(p.count).allSatisfy(\.isNumber) }
        return prefixed("en") || prefixed("bridge")
    }

    /// S6 "LAN only": private/local unicast IPv4 a tablet on the same network can use: RFC 1918 (10/8, 172.16/12, 192.168/16) and
    /// CGNAT 100.64/10 (some routers and hotspots hand it out on the LAN side). Public addresses (an en* with a directly assigned
    /// public IP) are never bound. Link-local 169.254/16 stays excluded: it only appears when DHCP failed, so no tablet is on it
    /// and binding there would only widen exposure.
    static func isUsableLanIPv4(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4, parts.allSatisfy({ $0.count <= 3 && $0.allSatisfy(\.isASCII) }) else { return false }
        let p = parts.compactMap { Int($0) }
        guard p.count == 4, p.allSatisfy({ (0...255).contains($0) }) else { return false }
        return p[0] == 10 || (p[0] == 172 && (16...31).contains(p[1])) || (p[0] == 192 && p[1] == 168) || (p[0] == 100 && (64...127).contains(p[1]))
    }

    private static func rfc1918(_ ip: String) -> Bool {
        let p = ip.split(separator: ".").compactMap { Int($0) }
        guard p.count == 4 else { return false }
        return p[0] == 10 || (p[0] == 172 && (16...31).contains(p[1])) || (p[0] == 192 && p[1] == 168)
    }

    struct RawAddress { let name: String; let ip: String; let up: Bool; let running: Bool; let loopback: Bool }

    /// The addresses to listen on, best first: RFC 1918 before CGNAT, then interface order (en0 before en1, bridge after en), then address.
    static func select(_ raw: [RawAddress]) -> [LanAddress] {
        func rank(_ n: String) -> (Int, Int) {
            let digits = Int(n.drop(while: { !$0.isNumber })) ?? 0
            return (n.hasPrefix("en") ? 0 : 1, digits)
        }
        let ok = raw.filter { $0.up && $0.running && !$0.loopback && isLanInterfaceName($0.name) && isUsableLanIPv4($0.ip) }
        let sorted = ok.sorted { a, b in
            let (pa, pb) = (rfc1918(a.ip), rfc1918(b.ip))
            if pa != pb { return pa }
            let (ra, rb) = (rank(a.name), rank(b.name))
            if ra != rb { return ra < rb }
            return a.ip < b.ip
        }
        var seen = Set<String>()
        return sorted.filter { seen.insert($0.ip).inserted }.map { LanAddress(name: $0.name, ip: $0.ip) }
    }

    static func current() -> [LanAddress] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var raw: [RawAddress] = []
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = p {
            defer { p = cur.pointee.ifa_next }
            guard let sa = cur.pointee.ifa_addr, sa.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var sin = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            guard inet_ntop(AF_INET, &sin.sin_addr, &buf, socklen_t(buf.count)) != nil else { continue }
            let f = Int32(cur.pointee.ifa_flags)
            raw.append(RawAddress(name: String(cString: cur.pointee.ifa_name), ip: String(cString: buf),
                                  up: f & IFF_UP != 0, running: f & IFF_RUNNING != 0, loopback: f & IFF_LOOPBACK != 0))
        }
        return select(raw)
    }

    /// Host for the pairing link: the best LAN IPv4 while Wi-Fi is on, otherwise the USB endpoint (127.0.0.1).
    static func pairingHost(wifiEnabled: Bool, addresses: [LanAddress] = Lan.current()) -> String {
        wifiEnabled ? (addresses.first?.ip ?? "127.0.0.1") : "127.0.0.1"
    }
}

/// SHA-256 of the 65-byte host static key as 64 lowercase hex characters: the `fp` Bonjour TXT value the tablet matches against its pin.
/// It only selects which advertisement to try; trust still comes from the handshake (the tablet checks the host confirm under the pin).
func hostFingerprint(_ publicKey: Data) -> String { hexString(Data(SHA256.hash(data: publicKey))) }

/// Human-readable form for confirmation dialogs: the first 16 bytes in groups of four hex digits ("A1B2 C3D4 ...").
func fingerprintDisplay(_ publicKey: Data) -> String {
    let hex = hostFingerprint(publicKey).prefix(32).uppercased()
    return stride(from: 0, to: hex.count, by: 4).map { i in
        let s = hex.index(hex.startIndex, offsetBy: i); return String(hex[s..<hex.index(s, offsetBy: 4)])
    }.joined(separator: " ")
}

/// Bonjour `_sparepane._tcp` through the dns_sd C API (works on a dispatch queue, so it also runs in the CLI host which has no run loop).
/// One registration per LAN interface, so the service is never advertised on tunnels. TXT: v=4, fp=<hex SHA-256 of hs>, ip=<LAN IPv4 list>.
final class BonjourAdvertiser {
    private let queue = DispatchQueue(label: "td.bonjour")
    private var refs: [String: DNSServiceRef] = [:]    // ip -> registration that succeeded
    private var signature = ""                         // what the live registrations advertise (port, key, addresses)
    private var failedLogged = Set<String>()
    private let name: String
    private let ifIndex: (String) -> UInt32

    init(name: String = Host.current().localizedName ?? "Mac", ifIndex: @escaping (String) -> UInt32 = { if_nametoindex($0) }) {
        self.name = String(PairingURI.truncatedUTF8(name, maxBytes: 60))
        self.ifIndex = ifIndex
    }

    /// TXT values are at most 255 bytes: the `ip` list keeps whole addresses only (never cut mid-address), in the given order.
    static func ipList(_ ips: [String], maxBytes: Int = 255) -> String {
        var out = ""
        for ip in ips {
            let next = out.isEmpty ? ip : out + "," + ip
            if next.utf8.count > maxBytes { break }
            out = next
        }
        return out
    }

    /// Registers one service per address. The signature is only kept for registrations that succeeded: an address whose registration
    /// failed (no interface index, dns_sd error) is retried on the next call, without touching the ones that work. Returns the
    /// addresses that are registered afterwards.
    @discardableResult
    func publish(port: UInt16, fingerprint: String, addresses: [LanAddress]) -> [String] {
        queue.sync {
            let sig = "\(port)|\(fingerprint)|" + addresses.map { "\($0.name)=\($0.ip)" }.joined(separator: ",")
            if sig != signature { stopLocked(); signature = sig; failedLogged = [] }
            let ips = Self.ipList(addresses.map(\.ip))
            for a in addresses where refs[a.ip] == nil {
                if let ref = register(a, port: port, fingerprint: fingerprint, ips: ips) {
                    refs[a.ip] = ref
                    failedLogged.remove(a.ip)
                    print("[bonjour] advertising _sparepane._tcp on \(a.name) (\(a.ip):\(port))")
                }
            }
            return addresses.map(\.ip).filter { refs[$0] != nil }
        }
    }

    private func logFailure(_ a: LanAddress, _ why: String) {
        if failedLogged.insert(a.ip).inserted { print("[bonjour] could not advertise on \(a.name): \(why) (will retry)") }
    }

    private func register(_ a: LanAddress, port: UInt16, fingerprint: String, ips: String) -> DNSServiceRef? {
        let idx = ifIndex(a.name)
        guard idx != 0 else { logFailure(a, "no interface index"); return nil }
        // A nil buffer makes dns_sd allocate (and grow) the TXT storage itself; TXTRecordDeallocate frees it. A caller-supplied buffer
        // would have to outlive every TXTRecord* call, which an inout-to-pointer argument does not guarantee.
        var txt = TXTRecordRef()
        TXTRecordCreate(&txt, 0, nil)
        defer { TXTRecordDeallocate(&txt) }
        for (k, v) in [("v", "4"), ("fp", fingerprint), ("ip", ips)] {
            let bytes = Array(v.utf8)
            guard bytes.count <= 255 else { logFailure(a, "TXT value \(k) too long"); return nil }
            let e = TXTRecordSetValue(&txt, k, UInt8(bytes.count), bytes)
            guard e == kDNSServiceErr_NoError else { logFailure(a, "TXT \(k): error \(e)"); return nil }
        }
        var ref: DNSServiceRef?
        let err = DNSServiceRegister(&ref, 0, idx, name, "_sparepane._tcp", nil, nil, port.bigEndian,
                                     TXTRecordGetLength(&txt), TXTRecordGetBytesPtr(&txt), nil, nil)
        guard err == kDNSServiceErr_NoError, let ref else { logFailure(a, "error \(err)"); return nil }
        DNSServiceSetDispatchQueue(ref, queue)
        return ref
    }

    func stop() { queue.sync { signature = ""; failedLogged = []; stopLocked() } }

    private func stopLocked() {
        for (_, r) in refs { DNSServiceRefDeallocate(r) }
        if !refs.isEmpty { print("[bonjour] stopped advertising") }
        refs = [:]
    }
}

/// Owns the Wi-Fi side of a running host: the LAN listeners of the Server, the Bonjour advertisement and the re-evaluation when the
/// network changes. Everything runs on the main queue. Disabled = no listener, no advertisement, any Wi-Fi client is cut.
final class WifiController {
    private let server: Server
    private let auth: HostAuth
    private let advertiser: BonjourAdvertiser
    private let monitor = NWPathMonitor()
    private var timer: DispatchSourceTimer?
    private(set) var enabled: Bool
    private(set) var addresses: [LanAddress] = []   // currently listened on (bound)
    private var running = false
    /// Called on the main queue when `addresses` changed.
    var onChange: (() -> Void)?
    private let lister: () -> [LanAddress]

    init(server: Server, auth: HostAuth, enabled: Bool, lister: @escaping () -> [LanAddress] = Lan.current,
         advertiser: BonjourAdvertiser = BonjourAdvertiser()) {
        self.advertiser = advertiser; self.server = server; self.auth = auth; self.enabled = enabled; self.lister = lister
    }

    func start() {
        guard !running else { return }
        running = true
        reconcile()
        monitor.pathUpdateHandler = { [weak self] _ in DispatchQueue.main.async { self?.reconcile() } }
        monitor.start(queue: DispatchQueue(label: "td.netmon"))
        // Backstop: an address change on the same interface does not always produce a path update.
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + 5, repeating: 5)
        t.setEventHandler { [weak self] in self?.reconcile() }
        t.resume(); timer = t
    }

    func stop() {
        guard running else { return }
        running = false
        monitor.cancel(); timer?.cancel(); timer = nil
        advertiser.stop()
        _ = server.setWifi(addresses: [])
        addresses = []
    }

    func setEnabled(_ on: Bool) {
        enabled = on
        if running { reconcile() }
    }

    func reconcile() {
        guard running else { return }
        let wanted = enabled ? lister() : []
        let bound = server.setWifi(addresses: wanted.map(\.ip))
        let now = wanted.filter { bound.contains($0.ip) }
        if now.isEmpty { advertiser.stop() }
        else { advertiser.publish(port: server.wifiPort, fingerprint: hostFingerprint(auth.identity.publicKey), addresses: now) }
        if now != addresses { addresses = now; onChange?() }
    }

    /// Menu text: "Wi-Fi: 192.168.1.20:7070", "Wi-Fi: off", "Wi-Fi: no network".
    var statusText: String {
        if !enabled { return "Wi-Fi: off" }
        guard let first = addresses.first else { return "Wi-Fi: no network" }
        return "Wi-Fi: \(first.ip):\(server.wifiPort)" + (addresses.count > 1 ? " (+\(addresses.count - 1))" : "")
    }
}
