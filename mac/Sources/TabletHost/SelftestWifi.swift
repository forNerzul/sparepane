import Foundation
import Darwin
import CryptoKit

// T4/S3/S6 self-tests: LAN interface selection, the fingerprint, and the Wi-Fi listener rules of the Server
// (bound only to the given address, enabled/disabled, USB preferred over Wi-Fi, per-transport pending cap).

private func fixedKey(_ b: UInt8) -> V4.PrivateKey { try! V4.PrivateKey(rawRepresentation: Data(repeating: b, count: 32)) }

func selfTestWifi() -> Int {
    var failures = 0
    func ok(_ name: String, _ cond: Bool, _ detail: @autoclosure () -> String = "") {
        if cond { print("PASS \(name)") } else { failures += 1; print("FAIL \(name) \(detail())") }
    }
    func eq<T: Equatable>(_ name: String, _ got: T, _ want: T) { ok(name, got == want, "got \(got) want \(want)") }

    // --- interface selection (pure)
    func raw(_ n: String, _ ip: String, up: Bool = true, running: Bool = true, lo: Bool = false) -> Lan.RawAddress {
        Lan.RawAddress(name: n, ip: ip, up: up, running: running, loopback: lo)
    }
    let table = [
        raw("lo0", "127.0.0.1", lo: true), raw("utun3", "100.75.152.107"), raw("utun0", "10.8.0.2"), raw("ipsec0", "10.9.0.2"),
        raw("awdl0", "192.168.50.2"), raw("llw0", "192.168.60.2"), raw("gif0", "192.168.70.2"), raw("anpi0", "192.168.80.2"),
        raw("en0", "192.168.200.224"), raw("en5", "169.254.10.20"), raw("en7", "10.0.0.7", running: false), raw("en8", "10.0.0.8", up: false),
        raw("bridge100", "192.168.2.1"), raw("en1", "203.0.113.9"), raw("vmenet0", "192.168.64.1"), raw("enx", "10.1.1.1"), raw("en", "10.1.1.2"),
    ]
    let sel = Lan.select(table)
    eq("lan: only active non-loopback, non-tunnel IPv4 (private first, en before bridge)", sel.map(\.ip), ["192.168.200.224", "192.168.2.1", "203.0.113.9"])
    eq("lan: tunnels, awdl/llw, loopback, link-local, down and non-running interfaces are excluded",
       Set(sel.map(\.name)).isDisjoint(with: ["utun0", "utun3", "ipsec0", "awdl0", "llw0", "gif0", "anpi0", "lo0", "en5", "en7", "en8", "vmenet0", "enx", "en"]), true)
    eq("lan: best address of two en interfaces is en0's", Lan.select([raw("en1", "192.168.1.5"), raw("en0", "10.0.0.5")]).first?.name, "en0")
    eq("lan: duplicate addresses collapse", Lan.select([raw("en0", "10.0.0.5"), raw("bridge0", "10.0.0.5")]).count, 1)
    eq("lan: nothing usable -> empty", Lan.select([raw("lo0", "127.0.0.1", lo: true), raw("utun1", "10.0.0.2")]).isEmpty, true)
    eq("lan: pairing host is the USB endpoint when Wi-Fi is off", Lan.pairingHost(wifiEnabled: false, addresses: sel), "127.0.0.1")
    eq("lan: pairing host is the best LAN address when Wi-Fi is on", Lan.pairingHost(wifiEnabled: true, addresses: sel), "192.168.200.224")
    eq("lan: pairing host falls back to the USB endpoint without a LAN", Lan.pairingHost(wifiEnabled: true, addresses: []), "127.0.0.1")
    for bad in ["0.1.2.3", "127.0.0.1", "169.254.1.1", "224.0.0.1", "255.255.255.255", "1.2.3", "a.b.c.d", "256.1.1.1"] {
        eq("lan: \(bad) is not a usable LAN address", Lan.isUsableLanIPv4(bad), false)
    }

    // --- fingerprint: SHA-256 of the 65-byte key, same literal as the tablet's JVM test
    let hsPub = Data(hexData("04" + String(repeating: "00", count: 64)) ?? Data())
    eq("fingerprint: 64 lowercase hex characters", hostFingerprint(hsPub).count, 64)
    if let path = findVectorsFile(), let data = FileManager.default.contents(atPath: path),
       let file = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let keys = file["keys"] as? [String: Any],
       let hex = keys["hs_pub"] as? String, let key = hexData(hex) {
        eq("fingerprint: vector host key", hostFingerprint(key), "da35a142ef073d5a8b155a5bec3a7cdfc86c1cc3fd4fcd79ca7df849b6606b46")
        eq("fingerprint: display form (first 16 bytes, groups of four)", fingerprintDisplay(key), "DA35 A142 EF07 3D5A 8B15 5A5B EC3A 7CDF")
    } else { failures += 1; print("FAIL fingerprint: vectors file not found") }

    // --- Server
    final class Peer {
        let fd: Int32
        let th: Data, kcH: Data, kcC: Data
        /// Connects, runs the handshake up to (not including) the client confirm. nil if the host sent no valid hello.
        init?(ip: String, port: UInt16, hsPub: V4.PublicKey, cs: V4.PrivateKey, mode: UInt8, secret: Data?) {
            let sock = socket(AF_INET, SOCK_STREAM, 0)
            var a = sockaddr_in(); a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); a.sin_family = sa_family_t(AF_INET)
            a.sin_port = port.bigEndian; a.sin_addr.s_addr = inet_addr(ip)
            let r = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            var tv = timeval(tv_sec: 2, tv_usec: 0)
            setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            let ce = V4.PrivateKey()
            let ch = V4.clientHello(width: 1280, height: 800, mode: mode, ce: ce.publicKey.x963Representation, cs: cs.publicKey.x963Representation)
            guard r == 0, send(sock, Array(ch), ch.count, 0) == ch.count else { Darwin.close(sock); return nil }
            var hh = [UInt8](repeating: 0, count: 71); var got = 0
            while got < 71 { let n = hh.withUnsafeMutableBytes { recv(sock, $0.baseAddress! + got, 71 - got, 0) }; if n <= 0 { Darwin.close(sock); return nil }; got += n }
            let hhd = Data(hh)
            let t = V4.transcript(clientHello: ch, hostHello: hhd)
            guard let he = try? V4.PublicKey(x963Representation: hhd.suffix(65)), let ikm = try? V4.clientIkm(ce: ce, cs: cs, he: he, hs: hsPub, secret: secret) else { Darwin.close(sock); return nil }
            let k = V4.keys(ikm: ikm, th: t)
            fd = sock; th = t; kcH = k.kcH; kcC = k.kcC
        }
        func sendConfirm() { let c = V4.confirm(key: kcC, th: th); _ = send(fd, Array(c), c.count, 0) }
        /// True when the next 32 bytes are a valid host confirm (the host accepted this peer).
        func gotHostConfirm() -> Bool {
            var b = [UInt8](repeating: 0, count: 32); var got = 0
            while got < 32 { let n = b.withUnsafeMutableBytes { recv(fd, $0.baseAddress! + got, 32 - got, 0) }; if n <= 0 { return false }; got += n }
            return V4.confirmValid(Data(b), key: kcH, th: th)
        }
        /// True when the host closed the connection (EOF) within `seconds`; false on timeout or data.
        func closedByHost(within seconds: Int) -> Bool {
            var tv = timeval(tv_sec: seconds, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            var buf = [UInt8](repeating: 0, count: 65536)
            while true { let n = recv(fd, &buf, buf.count, 0); if n == 0 { return true }; if n < 0 { return false } }   // drains the hello record etc.
        }
        func close() { Darwin.close(fd) }
    }
    func connectOnly(_ ip: String, _ port: UInt16) -> Int32? {
        let s = socket(AF_INET, SOCK_STREAM, 0)
        var a = sockaddr_in(); a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); a.sin_family = sa_family_t(AF_INET)
        a.sin_port = port.bigEndian; a.sin_addr.s_addr = inet_addr(ip)
        let r = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        if r == 0 { return s }
        Darwin.close(s); return nil
    }
    func canConnect(_ ip: String, _ port: UInt16) -> Bool {
        guard let f = connectOnly(ip, port) else { return false }
        Darwin.close(f); return true
    }
    func rig(wifiPort: UInt16? = nil) -> (Server, HostAuth, V4.PrivateKey) {
        let hs = fixedKey(0x44)
        let auth = HostAuth(identity: HostIdentity(key: hs), paired: try! PairedStore(MemoryBlobStore()), secrets: PairingSecrets())
        let srv = Server(port: 0, width: 1280, height: 800, auth: auth, stats: Stats(), wifiPort: wifiPort)
        try! srv.start()
        return (srv, auth, hs)
    }
    func waitFor(_ cond: () -> Bool, _ seconds: Double = 2) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { if cond() { return true }; Thread.sleep(forTimeInterval: 0.05) }
        return cond()
    }

    // port 0: the server reads back what it got
    let (s0, _, _) = rig()
    ok("server: port 0 binds a free port and reports it", s0.boundPort != 0 && s0.wifiPort == s0.boundPort, "\(s0.boundPort)")
    eq("server: no Wi-Fi listener until asked", s0.wifiAddresses, [])
    eq("server: a bad address is not bound", s0.setWifi(addresses: ["0.0.0.0", "not-an-ip"]), [])
    s0.stop(); Thread.sleep(forTimeInterval: 0.4)

    guard let lan = Lan.current().first?.ip else {
        print("SKIP wifi server tests: this machine has no LAN IPv4 address")
        return failures
    }
    // Not a wildcard bind: with a separate Wi-Fi port, the loopback address must refuse it while the LAN address accepts.
    let probePort = UInt16.random(in: 50000..<60000)
    let (s1, auth1, hs1) = rig(wifiPort: probePort)
    eq("wifi: listener is bound to the LAN address", s1.setWifi(addresses: [lan]), [lan])
    eq("wifi: LAN address:wifiPort accepts", canConnect(lan, probePort), true)
    eq("wifi: loopback:wifiPort is refused (no wildcard bind)", canConnect("127.0.0.1", probePort), false)
    eq("wifi: disabling closes the listener", s1.setWifi(addresses: []), [])
    Thread.sleep(forTimeInterval: 0.6)
    eq("wifi: LAN address refused after disable", canConnect(lan, probePort), false)
    s1.stop(); Thread.sleep(forTimeInterval: 0.4)

    // Authentication over Wi-Fi, USB preference, replacement rules.
    let (srv, auth, hs) = rig()
    let usbPort = srv.boundPort
    srv.setWifi(addresses: [lan])
    let pubHS = hs.publicKey
    let tabletA = V4.PrivateKey(), tabletB = V4.PrivateKey()
    let secret = auth.secrets.issue()
    // 1. pairing over Wi-Fi (same handshake code) makes a Wi-Fi client current
    if let w = Peer(ip: lan, port: usbPort, hsPub: pubHS, cs: tabletA, mode: 1, secret: secret) {
        w.sendConfirm()
        ok("wifi: a tablet pairs over the LAN address (host confirm received)", w.gotHostConfirm())
        ok("wifi: the Wi-Fi client becomes current", waitFor { srv.hasClient })
        eq("wifi: currentTransport is .wifi", srv.currentTransport, .wifi)
        eq("wifi: pairing stored the tablet", auth.paired.contains(tabletA.publicKey.x963Representation), true)
        // 2. a USB client (paired B) authenticates -> replaces the Wi-Fi client
        _ = try? auth.paired.add(key: tabletB.publicKey.x963Representation, label: "B", now: Date())
        if let u = Peer(ip: "127.0.0.1", port: usbPort, hsPub: pubHS, cs: tabletB, mode: 0, secret: nil) {
            u.sendConfirm()
            ok("usb: authenticated USB client gets the host confirm while a Wi-Fi client is current", u.gotHostConfirm())
            ok("usb: the Wi-Fi client is replaced (connection closed by the host)", w.closedByHost(within: 3))
            ok("usb: currentTransport is .usb", waitFor { srv.currentTransport == .usb })
            // 3. a Wi-Fi client (paired A, mode 0) must NOT replace the USB client: no confirm, closed, USB stays
            if let w2 = Peer(ip: lan, port: usbPort, hsPub: pubHS, cs: tabletA, mode: 0, secret: nil) {
                w2.sendConfirm()
                ok("wifi: a Wi-Fi client does not replace a current USB client (no host confirm)", !w2.gotHostConfirm())
                eq("wifi: ...and the USB client is still current", srv.currentTransport, .usb)
                ok("wifi: ...and the USB connection is still open", !u.closedByHost(within: 1))
                w2.close()
            } else { ok("wifi: second Wi-Fi peer gets a hello", false) }
            // 3b. a refused Wi-Fi *pairing* must not burn the secret either
            let sec2 = auth.secrets.issue()
            if let w3 = Peer(ip: lan, port: usbPort, hsPub: pubHS, cs: V4.PrivateKey(), mode: 1, secret: sec2) {
                w3.sendConfirm()
                ok("wifi: pairing over Wi-Fi while USB is current gets nothing", !w3.gotHostConfirm())
                ok("wifi: ...and the pairing secret is not burned", auth.secrets.candidates().contains(sec2))
                eq("wifi: ...and nothing was stored", auth.paired.list.count, 2)
                w3.close()
            } else { ok("wifi: third Wi-Fi peer gets a hello", false) }
            u.close()
            ok("usb: after the USB client leaves nobody is current", waitFor { !srv.hasClient })
        } else { ok("usb: peer gets a hello", false) }
        w.close()
    } else { ok("wifi: peer gets a host hello over the LAN address", false) }

    // 4. Wi-Fi client authenticates, then Wi-Fi is switched off: the client is cut and new connections are refused
    if let w = Peer(ip: lan, port: usbPort, hsPub: pubHS, cs: tabletA, mode: 0, secret: nil) {
        w.sendConfirm()
        ok("wifi: paired tablet reconnects over Wi-Fi", w.gotHostConfirm() && waitFor { srv.currentTransport == .wifi && srv.hasClient })
        srv.setWifi(addresses: [])
        ok("wifi: switching Wi-Fi off cuts the Wi-Fi client", w.closedByHost(within: 3))
        ok("wifi: ...no client is current", waitFor { !srv.hasClient })
        Thread.sleep(forTimeInterval: 0.6)
        eq("wifi: ...and the LAN address is refused", canConnect(lan, usbPort), false)
        w.close()
    } else { ok("wifi: paired tablet reconnects over Wi-Fi", false) }
    // loopback still serves USB with Wi-Fi off
    if let u = Peer(ip: "127.0.0.1", port: usbPort, hsPub: pubHS, cs: tabletA, mode: 0, secret: nil) {
        u.sendConfirm()
        ok("usb: still works with Wi-Fi off", u.gotHostConfirm())
        u.close()
    } else { ok("usb: still works with Wi-Fi off (hello)", false) }
    _ = auth1; _ = hs1

    // 5. pending cap is per transport: a LAN flood never evicts a USB handshake in progress
    srv.setWifi(addresses: [lan])
    var silent: [Int32] = []
    if let usbIdle = connectOnly("127.0.0.1", usbPort) {
        for _ in 0..<(8 + 3) { if let f = connectOnly(lan, usbPort) { silent.append(f) } }
        Thread.sleep(forTimeInterval: 0.3)
        var tv = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(usbIdle, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var b = [UInt8](repeating: 0, count: 8)
        let n = recv(usbIdle, &b, 8, 0)
        ok("wifi: flooding the LAN listener does not evict a pending USB connection", n < 0 && errno == EAGAIN, "recv=\(n) errno=\(errno)")
        Darwin.close(usbIdle)
    } else { ok("wifi: idle USB connection", false) }
    for f in silent { Darwin.close(f) }
    srv.stop()
    Thread.sleep(forTimeInterval: 0.4)
    return failures
}
