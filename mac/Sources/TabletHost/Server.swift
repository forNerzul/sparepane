import Foundation
import Darwin

/// Loopback-only TCP server (S3, S5). One client at a time; a new connection replaces the old one.
final class Server {
    let port: UInt16
    let streamWidth: UInt16, streamHeight: UInt16
    let stats: Stats

    /// Called when the client asks for (or connects and needs) a keyframe.
    var onKeyframeRequest: (() -> Void)?
    /// Touch packets from the current client, delivered to the input injector (T3).
    var onTouch: ((TouchEvent) -> Void)?
    /// Called when the active client goes away or is replaced (T3 releases any held mouse button).
    var onDisconnect: (() -> Void)?

    private final class Conn {
        let fd: Int32
        var sentConfig: Data?
        var gotKeyframe = false
        var inFlight = 0          // packets queued/being written
        init(fd: Int32) { self.fd = fd }
    }

    private let lock = NSLock()
    private var current: Conn?
    private var latestConfig: Data?
    private let sendQueue = DispatchQueue(label: "td.send", qos: .userInteractive)
    private var listenFD: Int32 = -1

    var hasClient: Bool { lock.lock(); defer { lock.unlock() }; return current != nil }

    init(port: UInt16, width: UInt16, height: UInt16, stats: Stats) {
        self.port = port; self.streamWidth = width; self.streamHeight = height; self.stats = stats
    }

    func start() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw posix("socket") }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")   // loopback ONLY
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard r == 0 else { close(fd); throw posix("bind 127.0.0.1:\(port)") }
        guard listen(fd, 4) == 0 else { close(fd); throw posix("listen") }
        listenFD = fd
        Thread.detachNewThread { [weak self] in self?.acceptLoop() }
    }

    private func posix(_ what: String) -> NSError {
        NSError(domain: "Server", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "\(what): \(String(cString: strerror(errno)))"])
    }

    private func acceptLoop() {
        while true {
            let cfd = accept(listenFD, nil, nil)
            if cfd < 0 { if errno == EINTR { continue }; return }
            var one: Int32 = 1
            setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            var tv = timeval(tv_sec: 2, tv_usec: 0)   // a stuck peer must not block the sender forever
            setsockopt(cfd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            let conn = Conn(fd: cfd)
            Thread.detachNewThread { [weak self] in self?.serve(conn) }
        }
    }

    private func serve(_ conn: Conn) {
        var hello = [UInt8](repeating: 0, count: Proto.helloSize)
        guard readFully(conn.fd, &hello, Proto.helloSize), let (w, h) = Proto.parseHello(hello) else {
            print("[server] invalid hello, dropping connection"); close(conn.fd); return
        }
        // Replace any existing client.
        lock.lock()
        let old = current
        current = conn
        lock.unlock()
        if let old { shutdown(old.fd, SHUT_RDWR); close(old.fd); onDisconnect?() }
        print("[server] client connected (tablet \(w)x\(h), stream \(streamWidth)x\(streamHeight))")
        sendQueue.async { [self] in
            if !writeAll(conn.fd, Proto.hello(width: streamWidth, height: streamHeight)) { drop(conn) }
        }
        onKeyframeRequest?()

        var type = [UInt8](repeating: 0, count: 1)
        while readFully(conn.fd, &type, 1) {
            switch type[0] {
            case Proto.typeTouch:
                var b = [UInt8](repeating: 0, count: 7)   // action, index, count, x(2), y(2)
                guard readFully(conn.fd, &b, 7) else { drop(conn); return }
                // A replaced connection may still be draining its socket: only the current client drives input.
                if let action = TouchEvent.Action(rawValue: b[0]), isCurrent(conn) {
                    onTouch?(TouchEvent(action: action, pointerIndex: b[1], pointerCount: b[2],
                                        x: UInt16(b[3]) << 8 | UInt16(b[4]), y: UInt16(b[5]) << 8 | UInt16(b[6])))
                }
            case Proto.typeRequestKeyframe:
                onKeyframeRequest?()
            default:
                print("[server] unknown packet type \(type[0]), dropping client"); drop(conn); return
            }
        }
        drop(conn)
    }

    private func isCurrent(_ conn: Conn) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return current === conn
    }

    private func drop(_ conn: Conn) {
        lock.lock()
        let wasCurrent = current === conn
        if wasCurrent { current = nil }
        lock.unlock()
        if wasCurrent { print("[server] client disconnected"); shutdown(conn.fd, SHUT_RDWR); close(conn.fd); onDisconnect?() }
    }

    func publish(config: Data) {
        lock.lock(); latestConfig = config; lock.unlock()
    }

    /// Queues a frame for sending. Non-key frames are dropped if a packet is still pending (S2).
    func publish(frame: Data, isKey: Bool, pts: UInt64) {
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
        lock.unlock()
        let packet = Proto.packet(type: Proto.typeFrame, flags: isKey ? Proto.flagKeyframe : 0, ptsMicros: pts, payload: frame)
        let enqueued = DispatchTime.now()
        sendQueue.async { [self] in
            var ok = true
            if let cfgPacket { ok = writeAll(conn.fd, cfgPacket) }
            if ok { ok = writeAll(conn.fd, packet) }
            lock.lock(); conn.inFlight -= 1; lock.unlock()
            if ok {
                stats.sentFrame(encodedToSentMs: Double(DispatchTime.now().uptimeNanoseconds - enqueued.uptimeNanoseconds) / 1e6)
            } else { drop(conn) }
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

    private func readFully(_ fd: Int32, _ buf: inout [UInt8], _ count: Int) -> Bool {
        var off = 0
        while off < count {
            let n = buf.withUnsafeMutableBytes { recv(fd, $0.baseAddress! + off, count - off, 0) }
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return false }
            off += n
        }
        return true
    }
}
