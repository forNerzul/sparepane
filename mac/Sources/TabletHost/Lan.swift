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

    /// Unicast IPv4 that a tablet on the same network could use: not 0/8, loopback, link-local (169.254/16), multicast or reserved.
    static func isUsableLanIPv4(_ ip: String) -> Bool {
        let p = ip.split(separator: ".", omittingEmptySubsequences: false).compactMap { Int($0) }
        guard p.count == 4, p.allSatisfy({ (0...255).contains($0) }) else { return false }
        if p[0] == 0 || p[0] == 127 || p[0] >= 224 { return false }
        if p[0] == 169 && p[1] == 254 { return false }
        return true
    }

    static func isPrivate(_ ip: String) -> Bool {
        let p = ip.split(separator: ".").compactMap { Int($0) }
        guard p.count == 4 else { return false }
        return p[0] == 10 || (p[0] == 172 && (16...31).contains(p[1])) || (p[0] == 192 && p[1] == 168)
    }

    struct RawAddress { let name: String; let ip: String; let up: Bool; let running: Bool; let loopback: Bool }

    /// The addresses to listen on, best first: RFC 1918 before public, then interface order (en0 before en1, bridge after en), then address.
    static func select(_ raw: [RawAddress]) -> [LanAddress] {
        func rank(_ n: String) -> (Int, Int) {
            let digits = Int(n.drop(while: { !$0.isNumber })) ?? 0
            return (n.hasPrefix("en") ? 0 : 1, digits)
        }
        let ok = raw.filter { $0.up && $0.running && !$0.loopback && isLanInterfaceName($0.name) && isUsableLanIPv4($0.ip) }
        let sorted = ok.sorted { a, b in
            if isPrivate(a.ip) != isPrivate(b.ip) { return isPrivate(a.ip) }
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
    private var refs: [String: DNSServiceRef] = [:]    // ip -> registration
    private var signature = ""
    private let name: String

    init(name: String = Host.current().localizedName ?? "Mac") {
        self.name = String(PairingURI.truncatedUTF8(name, maxBytes: 60))
    }

    func publish(port: UInt16, fingerprint: String, addresses: [LanAddress]) {
        queue.sync {
            let sig = "\(port)|\(fingerprint)|" + addresses.map { "\($0.name)=\($0.ip)" }.joined(separator: ",")
            if sig == signature { return }
            signature = sig
            stopLocked()
            let ips = addresses.map(\.ip).joined(separator: ",")
            for a in addresses {
                let idx = if_nametoindex(a.name)
                guard idx != 0 else { continue }
                var txt = TXTRecordRef()
                var buf = [UInt8](repeating: 0, count: 512)
                TXTRecordCreate(&txt, UInt16(buf.count), &buf)
                for (k, v) in [("v", "4"), ("fp", fingerprint), ("ip", ips)] {
                    let bytes = Array(v.utf8)
                    TXTRecordSetValue(&txt, k, UInt8(min(bytes.count, 255)), bytes)
                }
                var ref: DNSServiceRef?
                let err = DNSServiceRegister(&ref, 0, idx, name, "_sparepane._tcp", nil, nil, port.bigEndian,
                                             TXTRecordGetLength(&txt), TXTRecordGetBytesPtr(&txt), nil, nil)
                TXTRecordDeallocate(&txt)
                if err == kDNSServiceErr_NoError, let ref {
                    DNSServiceSetDispatchQueue(ref, queue)
                    refs[a.ip] = ref
                    print("[bonjour] advertising _sparepane._tcp on \(a.name) (\(a.ip):\(port))")
                } else { print("[bonjour] could not advertise on \(a.name): error \(err)") }
            }
        }
    }

    func stop() { queue.sync { signature = ""; stopLocked() } }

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
    private let advertiser = BonjourAdvertiser()
    private let monitor = NWPathMonitor()
    private var timer: DispatchSourceTimer?
    private(set) var enabled: Bool
    private(set) var addresses: [LanAddress] = []   // currently listened on (bound)
    private var running = false
    /// Called on the main queue when `addresses` changed.
    var onChange: (() -> Void)?
    private let lister: () -> [LanAddress]

    init(server: Server, auth: HostAuth, enabled: Bool, lister: @escaping () -> [LanAddress] = Lan.current) {
        self.server = server; self.auth = auth; self.enabled = enabled; self.lister = lister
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
