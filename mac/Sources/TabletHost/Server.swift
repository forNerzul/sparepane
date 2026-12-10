import Foundation
import Darwin

/// TCP server (S5, S6): a loopback listener (USB, `adb reverse`) and, while Wi-Fi is enabled, one listener per LAN IPv4 address
/// (never a wildcard bind). Both run the same v4 handshake code. One client at a time; a new *authenticated* connection replaces
/// the old one, except that a Wi-Fi client never replaces a current USB client (USB is preferred).
final class Server {
    /// Requested port for the loopback listener; 0 picks a free one (self-tests): read it back from `boundPort`.
    let port: UInt16
    /// Port the Wi-Fi listeners use: `wifiPortOverride`, else the port the loopback listener actually got.
    private(set) var boundPort: UInt16 = 0
    private var wifiPortOverride: UInt16?
    var wifiPort: UInt16 { wifiPortOverride ?? boundPort }
    /// Size announced in the host hello. Set at init; with `onClientPanel` it follows the panel of the client being admitted.
    private(set) var streamWidth: UInt16, streamHeight: UInt16
    let stats: Stats
    private let auth: HostAuth

    /// S2: called (on the connection's thread, outside every lock) once a client authenticated and BEFORE it becomes current, with its
    /// panel size from the hello. Reconfigures display/capture/encoder for it and returns the stream size to announce; nil rejects
    /// the client. Calls are serialized (one client at a time). Unset (self-tests): the stream size given at init is kept.
    var onClientPanel: ((ClientPanel) -> (UInt16, UInt16)?)?
    private let panelLock = NSLock()   // held from the panel callback until the client became current (order: panelLock, then lock)

    /// Called when the client asks for (or connects and needs) a keyframe.
    var onKeyframeRequest: (() -> Void)?
    /// Touch packets from the current client, delivered to the input injector (T3).
    var onTouch: ((TouchEvent) -> Void)?
    /// Called when the active client goes away or is replaced (T3 releases any held mouse button).
    var onDisconnect: (() -> Void)?
    /// Called after a client is authenticated and became the current one (starts the cursor tracker, S11b).
    var onConnect: (() -> Void)?

    private final class Conn {
        let fd: Int32
        var sentConfig: Data?
        var gotKeyframe = false
        var inFlight = 0          // packets queued/being written
        var pendingImage: Data?   // newest cursor image not yet written (S10); guarded by Server.lock
        var pendingPos: Data?     // newest cursor position not yet written: older ones are overwritten, never queued
        var flushQueued = false   // a cursor flush job is on sendQueue
        var clientKey: Data?      // authenticated client's static key (set when it becomes current)
        var send: V4.RecordCipher?   // host -> client; only used on sendQueue (and before the conn is published)
        var refs = 1              // reader thread + every queued send; guarded by Server.lock. fd is closed when it hits 0
        let transport: Transport
        let listenerIP: String?   // Wi-Fi: the LAN address it arrived on (the connection is cut when that address goes away)
        let listener: Listener?   // Wi-Fi: the exact listener it was accepted on (a re-bound address is a different listener)
        init(fd: Int32, transport: Transport, listenerIP: String?, listener: Listener?) {
            self.fd = fd; self.transport = transport; self.listenerIP = listenerIP; self.listener = listener
        }
    }

    /// One bound listening socket. `closing` and `exited` are guarded by Server.lock. Closing is requested by waking the accept loop
    /// through a pipe (it never waits out its poll interval); the loop closes the listening fd and signals `done`, so a caller that
    /// must re-bind the same address can wait for the fd to be gone.
    private final class Listener {
        let fd: Int32; let transport: Transport; let ip: String
        var closing = false
        var exited = false
        let wakeRead: Int32, wakeWrite: Int32
        let done = DispatchSemaphore(value: 0)
        init(fd: Int32, transport: Transport, ip: String) {
            self.fd = fd; self.transport = transport; self.ip = ip
            var p: [Int32] = [-1, -1]
            if pipe(&p) == 0 { _ = fcntl(p[1], F_SETFL, O_NONBLOCK) }
            wakeRead = p[0]; wakeWrite = p[1]
        }
        /// Must hold Server.lock.
        func requestCloseLocked() {
            closing = true
            if !exited, wakeWrite >= 0 { var b: UInt8 = 1; _ = write(wakeWrite, &b, 1) }
        }
    }

    private let lock = NSLock()
    private var current: Conn?
    private var latestConfig: Data?
    private var latestImage: Data?   // newest cursor image / position packets, replayed to a client right after auth
    private var latestPos: Data?
    private let sendQueue = DispatchQueue(label: "td.send", qos: .userInteractive)
    private var wifiListeners: [String: Listener] = [:]   // LAN ip -> listener; guarded by lock
    private var wifiEnabled = false                        // guarded by lock: any Wi-Fi listener exists / Wi-Fi clients are admissible

    var hasClient: Bool { lock.lock(); defer { lock.unlock() }; return current != nil }
    /// Static key of the authenticated current client (menu bar app: connected tablet label).
    var currentClientKey: Data? { lock.lock(); defer { lock.unlock() }; return current?.clientKey }
    /// Transport of the current client (which listener it came through).
    var currentTransport: Transport { lock.lock(); defer { lock.unlock() }; return current?.transport ?? .usb }
    /// LAN addresses with a bound Wi-Fi listener.
    var wifiAddresses: [String] { lock.lock(); defer { lock.unlock() }; return wifiListeners.keys.sorted() }
    private var stopped = false   // guarded by lock

    init(port: UInt16, width: UInt16, height: UInt16, auth: HostAuth, stats: Stats, wifiPort: UInt16? = nil) {
        self.auth = auth; self.port = port; self.streamWidth = width; self.streamHeight = height; self.stats = stats
        self.wifiPortOverride = wifiPort
    }

    /// Binds `ip:port` (an explicit address, never INADDR_ANY) and starts listening. Returns the fd and the port actually bound.
    private func bindListener(ip: String, port: UInt16) throws -> (Int32, UInt16) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw posix("socket") }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, ip, &addr.sin_addr) == 1, addr.sin_addr.s_addr != 0 else { close(fd); throw NSError(domain: "Server", code: 22, userInfo: [NSLocalizedDescriptionKey: "bad listen address \(ip)"]) }
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard r == 0 else { let e = posix("bind \(ip):\(port)"); close(fd); throw e }
        guard listen(fd, 32) == 0 else { let e = posix("listen"); close(fd); throw e }
        var bound = sockaddr_in(); var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
        return (fd, UInt16(bigEndian: bound.sin_port))
    }

    /// Starts the loopback (USB) listener on 127.0.0.1 only.
    func start() throws {
        let (fd, bound) = try bindListener(ip: "127.0.0.1", port: port)
        boundPort = bound
        let l = Listener(fd: fd, transport: .usb, ip: "127.0.0.1")
        Thread.detachNewThread { [weak self] in self?.acceptLoop(l) }
    }

    /// Wi-Fi listeners (S6): exactly one per given LAN IPv4 address, bound to that address only; listeners for addresses that
    /// are no longer given are closed and the connections that arrived through them are cut. An empty list disables Wi-Fi: no
    /// listener, and any Wi-Fi client or pending Wi-Fi handshake is cut. Returns the addresses that are bound afterwards (a failed
    /// bind is logged and left out; the caller retries on its next evaluation).
    @discardableResult
    func setWifi(addresses: [String]) -> [String] {
        lock.lock()
        if stopped { lock.unlock(); return [] }
        let want = Set(addresses)
        var closed: [Listener] = []
        for (ip, l) in wifiListeners where !want.contains(ip) {
            l.requestCloseLocked(); closed.append(l)
            wifiListeners[ip] = nil
            if let c = current, c.transport == .wifi, c.listenerIP == ip { shutdownLocked(c) }
            for c in pending where c.transport == .wifi && c.listenerIP == ip { shutdownLocked(c) }
        }
        let missing = addresses.filter { wifiListeners[$0] == nil }
        wifiEnabled = !want.isEmpty
        lock.unlock()
        // The old listening sockets must be closed before the same address is bound again (quick off/on): wait for each accept loop
        // to close its fd. It is woken at once, so this is milliseconds; the bound is only a safety net.
        for l in closed { _ = l.done.wait(timeout: .now() + 2) }
        var added: [(String, Listener)] = []
        for ip in missing {
            do {
                let (fd, _) = try bindListener(ip: ip, port: wifiPort)
                added.append((ip, Listener(fd: fd, transport: .wifi, ip: ip)))
            } catch { print("[server] Wi-Fi listener on \(ip) failed: \(error.localizedDescription)") }
        }
        lock.lock()
        for (ip, l) in added {
            if stopped || !wifiEnabled || wifiListeners[ip] != nil { l.requestCloseLocked() } else { wifiListeners[ip] = l }
        }
        let result = wifiListeners.keys.sorted()
        lock.unlock()
        for (ip, l) in added {
            Thread.detachNewThread { [weak self] in self?.acceptLoop(l) }
            print("[server] Wi-Fi listener on \(ip):\(wifiPort)")
        }
        return result
    }

    /// Menu bar app: stops listening and disconnects every peer (authenticated or not). Safe to call once; the Server is not reusable.
    func stop() {
        lock.lock()
        stopped = true
        wifiEnabled = false
        for (_, l) in wifiListeners { l.requestCloseLocked() }
        wifiListeners = [:]
        if let c = current { shutdownLocked(c) }
        for c in pending { shutdownLocked(c) }
        lock.unlock()
        // The accept loop notices `stopped` within its poll interval and closes the listening socket; each reader closes its own fd.
    }

    private func posix(_ what: String) -> NSError {
        NSError(domain: "Server", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "\(what): \(String(cString: strerror(errno)))"])
    }

    private func acceptLoop(_ listener: Listener) {
        let listenFD = listener.fd
        defer {
            lock.lock(); listener.exited = true; lock.unlock()
            close(listenFD)
            if listener.wakeRead >= 0 { close(listener.wakeRead) }
            if listener.wakeWrite >= 0 { close(listener.wakeWrite) }
            listener.done.signal()
        }
        while true {
            lock.lock(); let done = stopped || listener.closing; lock.unlock()
            if done { return }
            var p = [pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0), pollfd(fd: listener.wakeRead, events: Int16(POLLIN), revents: 0)]
            let pr = poll(&p, 2, 250)   // the wake pipe ends the loop at once; the timeout is a backstop (closing a listening fd under accept(2) is not reliable)
            if pr == 0 || (pr < 0 && errno == EINTR) { continue }
            if pr < 0 { return }
            if p[1].revents != 0 { return }
            let cfd = accept(listenFD, nil, nil)
            if cfd < 0 { if errno == EINTR || errno == EAGAIN || errno == ECONNABORTED { continue }; return }
            var one: Int32 = 1
            setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            var tv = timeval(tv_sec: 2, tv_usec: 0)   // a stuck peer must not block the sender forever
            setsockopt(cfd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            let conn = Conn(fd: cfd, transport: listener.transport, listenerIP: listener.transport == .wifi ? listener.ip : nil,
                            listener: listener.transport == .wifi ? listener : nil)
            // A connection accepted just as Wi-Fi was switched off or its address went away must not slip through.
            lock.lock(); let dead = listener.closing || stopped; lock.unlock()
            if dead { close(cfd); continue }
            Thread.detachNewThread { [weak self] in self?.serve(conn) }
        }
    }

    private static let helloTimeout: TimeInterval = 3
    private static let maxPendingHellos = 8
    private var pending: [Conn] = []   // unauthenticated connections, oldest first; guarded by lock

    /// Must hold lock. Whether an authenticated `conn` may become (or stay a candidate to become) the current client: a Wi-Fi
    /// connection needs Wi-Fi to be enabled and never replaces a current USB client; USB always may (it replaces Wi-Fi).
    private func admissibleLocked(_ conn: Conn) -> Bool {
        if conn.transport == .usb { return true }
        if !wifiEnabled { return false }
        // Its own listener must still be registered: a connection accepted just before its address was removed never becomes current.
        guard let l = conn.listener, !l.closing, wifiListeners[l.ip] === l else { return false }
        if let c = current, c.transport == .usb { return false }
        return true
    }

    /// shutdown(2) under the lock, and only while a reference is still held: release() closes the fd only after
    /// the last ref drops (under this same lock), so a shutdown here can never hit a closed/reused fd number.
    private func shutdownLocked(_ conn: Conn) {
        if conn.refs > 0 { shutdown(conn.fd, SHUT_RDWR) }
    }

    /// Drops one reference; closes the fd exactly once, when the reader and every queued send are finished.
    /// Until then the fd number stays reserved, so it cannot be reused by a later connection.
    private func release(_ conn: Conn) {
        lock.lock(); conn.refs -= 1; let last = conn.refs == 0; lock.unlock()
        if last { close(conn.fd) }
    }

    /// v4 handshake (S5) with one hard overall deadline for everything below. Returns nil (after logging a reason that never
    /// includes key material or secrets) on any failure. Touches no shared state except reading the paired list and pairing
    /// secrets, so a bad peer cannot disturb the current client. The peer is sent at most the 71-byte host hello before it has
    /// proved itself; the host confirm only after the client confirm verified AND the commit (pairing secret burned, client stored) succeeded.
    private func authenticate(_ fd: Int32) -> (HostHandshake, HostHandshake.Established)? {
        let deadline = Date().addingTimeInterval(Server.helloTimeout)
        var hello = [UInt8](repeating: 0, count: V4.clientHelloSize)
        guard readFully(fd, &hello, hello.count, deadline: deadline) else { print("[server] rejected: hello not received in time"); return nil }
        let hs = HostHandshake(auth: auth)
        switch hs.begin(clientHello: hello) {
        case .failure(let e): print("[server] rejected: \(e.rawValue)"); return nil
        case .success(let hostHello): guard writeAll(fd, hostHello) else { return nil }
        }
        var confirm = [UInt8](repeating: 0, count: V4.confirmSize)
        guard readFully(fd, &confirm, confirm.count, deadline: deadline) else { print("[server] rejected: confirm not received in time"); return nil }
        switch hs.finish(confirm: confirm) {
        case .failure(let e): print("[server] rejected: \(e.rawValue)"); return nil
        case .success(let est): return (hs, est)   // the host confirm is written by serve(), only after the commit
        }
    }

    /// Seals one v3 packet as a record and writes it. Only called on sendQueue (it owns the send counter and keeps wire order).
    private func sendRecord(_ conn: Conn, _ plain: Data) -> Bool {
        guard plain.count + V4.tagSize <= V4.maxHostRecord, let wire = conn.send?.sealWire(plain) else { return false }
        return writeAll(conn.fd, wire)
    }

    private func serve(_ conn: Conn) {
        defer { release(conn) }
        // At the cap, evict the OLDEST pending connection (shutdown only; its own reader closes it), so silent
        // peers can never lock out a fresh reconnect.
        // The cap is per transport: a flood on the LAN can evict other LAN handshakes but never a USB one.
        lock.lock()
        var evicted: Conn?
        if pending.filter({ $0.transport == conn.transport }).count >= Server.maxPendingHellos,
           let i = pending.firstIndex(where: { $0.transport == conn.transport }) { evicted = pending.remove(at: i); shutdownLocked(evicted!) }
        pending.append(conn)
        lock.unlock()
        if evicted != nil { print("[server] too many pending connections: evicting the oldest") }
        let result = authenticate(conn.fd)
        // Claim the connection: it must still be pending (not evicted, server not stopped). Leaving `pending` here means no eviction
        // can hit it between the commit and the confirm below, and the claim happens BEFORE anything is burned or stored.
        lock.lock()
        let stillPending = pending.firstIndex { $0 === conn }.map { pending.remove(at: $0) } != nil
        let running = !stopped && admissibleLocked(conn)
        lock.unlock()
        guard stillPending, running, let (hs, est) = result else { return }
        let (w, h) = (est.width, est.height)
        // Commit first (mode 1: burn the pairing secret and store the tablet, atomically; mode 0: nothing), THEN confirm. On any
        // commit failure (secret raced/expired, store full or unwritable) the peer gets nothing more and the connection closes:
        // a tablet must never pin a host that did not remember it.
        let hostConfirm: Data
        switch hs.commit(est, label: "Tablet \(w)x\(h)") {
        case .failure(let e): print("[server] rejected: \(e.rawValue)"); return
        case .success(let c):
            hostConfirm = c
            if est.mode == V4.modePairing { print("[server] paired a new tablet (\(auth.paired.list.count) paired)") }
        }
        guard writeAll(conn.fd, hostConfirm) else { return }

        panelLock.lock()
        // A client that will not be admitted (Wi-Fi while USB is current, server stopped) must never reconfigure the display.
        lock.lock(); let admit = !stopped && admissibleLocked(conn); lock.unlock()
        if !admit { panelLock.unlock(); return }
        let panel = ClientPanel(width: Int(w), height: Int(h), widthMM10: est.widthMM10, heightMM10: est.heightMM10)
        if let onClientPanel {
            guard let (sw, sh) = onClientPanel(panel) else { panelLock.unlock(); print("[server] cannot set up the display for this client, dropping it"); return }
            lock.lock(); streamWidth = sw; streamHeight = sh; lock.unlock()
        }

        // Authenticated: replace any existing client. The swap happens under the lock; onDisconnect (release of any
        // held button) is called only AFTER the swap. Touches are dispatched under the same lock after an isCurrent
        // check (see below), so every touch the old client got accepted was enqueued to the injector before the
        // swap, and the release enqueued here is ordered after all of them: no stale event can follow the release.
        lock.lock()
        if stopped || !admissibleLocked(conn) { lock.unlock(); panelLock.unlock(); return }   // stop()/Wi-Fi off/USB arrived while this connection was between claim and publication
        let old = current
        conn.send = est.send
        conn.clientKey = est.clientKey
        current = conn
        conn.refs += 1   // for the queued hello below
        let (helloW, helloH) = (streamWidth, streamHeight)
        if let old { shutdownLocked(old) }
        // The hello is queued while `current` is swapped, so nothing a publisher queues for this client (frames,
        // cursor packets: they all see `current == conn` only after this section) can precede it on the wire.
        sendQueue.async { [self] in
            if !sendRecord(conn, Proto.hello(width: helloW, height: helloH)) { drop(conn) }
            release(conn)
        }
        conn.pendingImage = latestImage; conn.pendingPos = latestPos   // S10: current cursor, right after the hello
        scheduleFlushLocked(conn)
        lock.unlock()
        panelLock.unlock()   // the new client is current: the next one may reconfigure
        if old != nil { onDisconnect?() }
        print("[server] client connected over \(conn.transport == .usb ? "USB" : "Wi-Fi") (panel \(w)x\(h)\(panel.widthMM.map { ", \($0) x \(panel.heightMM ?? 0) mm" } ?? ""), stream \(helloW)x\(helloH), \(est.mode == V4.modePairing ? "pairing" : "paired"))")
        onConnect?()
        onKeyframeRequest?()

        // Records from the client: u32 length, AES-GCM ciphertext+tag (bounded). A bad tag, a counter gap/replay, a bad length or an
        // unknown/ill-formed packet drops this client only. One v3 input packet per record.
        var recv = est.recv
        var lenBuf = [UInt8](repeating: 0, count: 4)
        while readFully(conn.fd, &lenBuf, 4) {
            let n = Int(UInt32(lenBuf[0]) << 24 | UInt32(lenBuf[1]) << 16 | UInt32(lenBuf[2]) << 8 | UInt32(lenBuf[3]))
            guard n > V4.tagSize, n <= V4.maxClientRecord else { print("[server] bad record length, dropping client"); drop(conn); return }
            var ct = [UInt8](repeating: 0, count: n)
            guard readFully(conn.fd, &ct, n) else { drop(conn); return }
            guard let p = recv.open(Data(ct)) else { print("[server] record failed authentication, dropping client"); drop(conn); return }
            let b = [UInt8](p)
            switch b[0] {
            case Proto.typeTouch:
                guard b.count == 8 else { print("[server] malformed touch packet, dropping client"); drop(conn); return }   // type, action, index, count, x(2), y(2)
                // A replaced connection may still be draining its socket: only the current client drives input.
                // The check and the dispatch are one critical section w.r.t. replacement (which swaps `current`
                // under this same lock). onTouch only enqueues to the injector's serial queue, so holding the lock is cheap.
                if let action = TouchEvent.Action(rawValue: b[1]) {
                    lock.lock()
                    if current === conn {
                        onTouch?(TouchEvent(action: action, pointerIndex: b[2], pointerCount: b[3],
                                            x: UInt16(b[4]) << 8 | UInt16(b[5]), y: UInt16(b[6]) << 8 | UInt16(b[7])))
                    }
                    lock.unlock()
                }
            case Proto.typeRequestKeyframe:
                guard b.count == 1 else { print("[server] malformed keyframe request, dropping client"); drop(conn); return }
                onKeyframeRequest?()
            default:
                print("[server] unknown packet type \(b[0]), dropping client"); drop(conn); return
            }
        }
        drop(conn)
    }

    /// Drops the current client (its pipeline is gone) and tells the owner.
    func dropCurrent() {
        lock.lock()
        let old = current
        if let old { current = nil; shutdownLocked(old) }
        lock.unlock()
        if old != nil { print("[server] client disconnected"); onDisconnect?() }
    }

    func clearClientPanel() { panelLock.lock(); onClientPanel = nil; panelLock.unlock() }

    private func drop(_ conn: Conn) {
        lock.lock()
        let wasCurrent = current === conn
        if wasCurrent { current = nil; shutdownLocked(conn) }
        lock.unlock()
        if wasCurrent { print("[server] client disconnected"); onDisconnect?() }
    }

    /// Must hold lock. Queues one cursor flush job for `conn` unless one is already waiting.
    private func scheduleFlushLocked(_ conn: Conn) {
        guard !conn.flushQueued, conn.pendingImage != nil || conn.pendingPos != nil else { return }
        conn.flushQueued = true
        conn.refs += 1   // held by the queued flush
        sendQueue.async { [self] in
            lock.lock()
            let img = conn.pendingImage, pos = conn.pendingPos
            conn.pendingImage = nil; conn.pendingPos = nil; conn.flushQueued = false
            lock.unlock()
            // Image before position (S10); a position that was overwritten while this job waited is never sent.
            var ok = true
            if let img { ok = sendRecord(conn, img) }
            if ok, let pos { ok = sendRecord(conn, pos); if ok { stats.cursorPacket() } }   // S11d (R4-003): count what was written
            if !ok { drop(conn) }
            release(conn)
        }
    }

    /// S10: newest pointer position. Outside the frame-drop rule: only the newest pending position is kept per client.
    func publish(cursor: CursorPosition) {
        let packet = Proto.cursorPositionPacket(cursor)
        lock.lock(); defer { lock.unlock() }
        latestPos = packet
        guard let conn = current else { return }
        conn.pendingPos = packet
        scheduleFlushLocked(conn)
    }

    /// S10: cursor image (sent when it changes); written before the next position.
    func publish(cursor: CursorImage) {
        let packet = Proto.cursorImagePacket(cursor)
        lock.lock(); defer { lock.unlock() }
        latestImage = packet
        guard let conn = current else { return }
        conn.pendingImage = packet
        scheduleFlushLocked(conn)
    }

    func publish(config: Data) {
        lock.lock(); latestConfig = config; lock.unlock()
    }

    /// Queues a frame for sending. Non-key frames are dropped if a packet is still pending (S2).
    func publish(frame: Data, isKey: Bool, isRepeat: Bool = false, pts: UInt64) {
        lock.lock()
        guard let conn = current else { lock.unlock(); return }
        if !conn.gotKeyframe && !isKey { lock.unlock(); stats.droppedFrame(); return }
        if conn.inFlight > 0 && !isKey { lock.unlock(); stats.droppedFrame(); return }
        var cfgPacket: Data?
        if isKey, let cfg = latestConfig, conn.sentConfig != cfg {
            cfgPacket = Proto.packet(type: Proto.typeConfig, flags: 0, ptsMicros: pts, payload: cfg)
            conn.sentConfig = cfg
        }
        if isKey { conn.gotKeyframe = true }
        conn.inFlight += 1
        conn.refs += 1   // held by the queued send below
        lock.unlock()
        let packet = Proto.packet(type: Proto.typeFrame, flags: Proto.videoFlags(key: isKey, isRepeat: isRepeat), ptsMicros: pts, payload: frame)
        let enqueued = DispatchTime.now()
        sendQueue.async { [self] in
            var ok = true
            if let cfgPacket { ok = sendRecord(conn, cfgPacket) }
            if ok { ok = sendRecord(conn, packet) }
            lock.lock(); conn.inFlight -= 1; lock.unlock()
            if ok {
                stats.sentFrame(encodedToSentMs: Double(DispatchTime.now().uptimeNanoseconds - enqueued.uptimeNanoseconds) / 1e6)
            } else { drop(conn) }
            release(conn)
        }
    }

    private func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) -> Bool in
            var off = 0
            while off < buf.count {
                let n = send(fd, buf.baseAddress! + off, buf.count - off, 0)
                if n < 0 { if errno == EINTR { continue }; return false }
                if n == 0 { return false }
                off += n
            }
            return true
        }
    }

    /// Reads exactly `count` bytes. With a deadline, each wait is bounded by the time left (poll), so a peer
    /// that drips bytes cannot extend the hello phase.
    private func readFully(_ fd: Int32, _ buf: inout [UInt8], _ count: Int, deadline: Date? = nil) -> Bool {
        var off = 0
        while off < count {
            if let deadline {
                let ms = Int32(max(0, min(deadline.timeIntervalSinceNow * 1000, 10_000)))
                var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let r = poll(&p, 1, ms)
                if r < 0 && errno == EINTR { continue }
                if r <= 0 { return false }
            }
            let n = buf.withUnsafeMutableBytes { recv(fd, $0.baseAddress! + off, count - off, 0) }
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return false }
            off += n
        }
        return true
    }
}
