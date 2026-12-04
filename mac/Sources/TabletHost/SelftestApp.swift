import Foundation
import AppKit
import CoreImage

// Self-tests for the menu bar app's pure logic (T3/S7): state titles, adb device parsing, APK version policy,
// device tracking, USB pairing book, adb argument building.
func selfTestApp() -> Int {
    var failures = 0
    func eq<T: Equatable>(_ name: String, _ got: T, _ want: T) {
        if got == want { print("PASS \(name)") } else { failures += 1; print("FAIL \(name)\n  got:  \(got)\n  want: \(want)") }
    }

    eq("app: stopped title", HostPhase.stopped.title, "Stopped")
    eq("app: starting title", HostPhase.starting.title, "Starting…")
    eq("app: waiting title", HostPhase.waiting.title, "Waiting for tablet")
    eq("app: usb title", HostPhase.connected(.usb).title, "Connected over USB")
    eq("app: wifi title", HostPhase.connected(.wifi).title, "Connected over Wi-Fi")
    eq("app: failed title", HostPhase.failed("no display").title, "Error: no display")

    eq("phase: not running", hostPhase(running: false, connected: false, transport: .usb, failure: nil), .stopped)
    eq("phase: running, nobody connected", hostPhase(running: true, connected: false, transport: .usb, failure: nil), .waiting)
    eq("phase: connected over usb", hostPhase(running: true, connected: true, transport: .usb, failure: nil), .connected(.usb))
    eq("phase: connected over wifi", hostPhase(running: true, connected: true, transport: .wifi, failure: nil), .connected(.wifi))
    eq("phase: a failure while stopped shows the error", hostPhase(running: false, connected: false, transport: .usb, failure: "boom"), .failed("boom"))
    eq("phase: a stale connected flag never shows while stopped", hostPhase(running: false, connected: true, transport: .usb, failure: nil), .stopped)

    let devOut = """
    * daemon not running; starting now at tcp:5037
    * daemon started successfully
    List of devices attached
    R52ABC123\tdevice usb:1-1 product:gt5 model:SM_T535 device:gt5 transport_id:3
    emulator-5554\tdevice product:sdk model:sdk
    ZZ99\tunauthorized usb:1-2 transport_id:4
    192.168.1.9:5555\toffline

    """
    eq("adb: parse devices -l (daemon noise, header, blank line ignored)", parseAdbDevices(devOut),
       [AdbDevice(serial: "R52ABC123", state: "device"), AdbDevice(serial: "emulator-5554", state: "device"),
        AdbDevice(serial: "ZZ99", state: "unauthorized"), AdbDevice(serial: "192.168.1.9:5555", state: "offline")])
    eq("adb: empty list", parseAdbDevices("List of devices attached\n\n"), [])
    eq("adb: plain (non -l) lines", parseAdbDevices("List of devices attached\nABC\tdevice\n"), [AdbDevice(serial: "ABC", state: "device")])

    eq("apk: versionCode from dumpsys", parseInstalledVersionCode("Packages:\n  Package [dev.tablet.display] (abc):\n    versionCode=3 minSdk=30 targetSdk=30\n    versionName=1.2"), 3)
    eq("apk: takes the highest when listed twice", parseInstalledVersionCode("versionCode=2 minSdk=30\n versionCode=5 minSdk=30"), 5)
    eq("apk: not installed -> nil", parseInstalledVersionCode(""), nil)
    eq("apk: dumpsys without version -> nil", parseInstalledVersionCode("Unable to find package: dev.tablet.display"), nil)

    let b2 = BundledApk(versionCode: 2, sha256: "aa")
    eq("apk: missing -> install", apkNeedsInstall(installedVersionCode: nil, bundled: b2, lastInstalledSha: nil), true)
    eq("apk: older -> install", apkNeedsInstall(installedVersionCode: 1, bundled: b2, lastInstalledSha: "aa"), true)
    eq("apk: newer on device -> never downgrade", apkNeedsInstall(installedVersionCode: 3, bundled: b2, lastInstalledSha: nil), false)
    eq("apk: same version, same recorded build -> keep", apkNeedsInstall(installedVersionCode: 2, bundled: b2, lastInstalledSha: "aa"), false)
    eq("apk: same version, different build -> install", apkNeedsInstall(installedVersionCode: 2, bundled: b2, lastInstalledSha: "bb"), true)
    eq("apk: same version, unknown origin -> install once", apkNeedsInstall(installedVersionCode: 2, bundled: b2, lastInstalledSha: nil), true)

    var tr = DeviceTracker()
    let u1 = tr.update(ready: ["B", "A"])
    eq("tracker: first poll reports sorted appearances", u1.appeared, ["A", "B"])
    eq("tracker: ...and no disappearances", u1.gone, [])
    let u2 = tr.update(ready: ["B", "A"])
    eq("tracker: unchanged poll reports nothing", u2.appeared + u2.gone, [])
    let u3 = tr.update(ready: ["B", "C"])
    eq("tracker: unplug + plug", [u3.appeared, u3.gone], [["C"], ["A"]])
    let u4 = tr.update(ready: ["B", "C"])
    eq("tracker: stable again", u4.appeared + u4.gone, [])
    _ = tr.update(ready: [])
    eq("tracker: replug reconnects cleanly", tr.update(ready: ["B"]).appeared, ["B"])
    tr.reset()
    eq("tracker: reset (host restarted) re-reports present devices", tr.update(ready: ["B"]).appeared, ["B"])

    var book = UsbPairingBook()
    eq("pair: unknown tablet gets the URI", book.needsURI(serial: "A"), true)
    book.delivered(serial: "A", pairedCount: 0)
    eq("pair: still needs one until a pairing is observed", book.needsURI(serial: "A"), true)
    eq("pair: observing the same count changes nothing", book.observe(pairedCount: 0), false)
    eq("pair: a new paired tablet after delivery marks it", book.observe(pairedCount: 1), true)
    eq("pair: paired serial no longer gets the URI", book.needsURI(serial: "A"), false)
    eq("pair: another serial still does", book.needsURI(serial: "B"), true)
    eq("pair: stable count changes nothing", book.observe(pairedCount: 1), false)
    eq("pair: removing a tablet forgets all (URI is harmless, a missing one is not)", book.observe(pairedCount: 0), true)
    eq("pair: ...so A gets the URI again", book.needsURI(serial: "A"), true)
    eq("pair: persisted set restores", UsbPairingBook(pairedSerials: ["Z"]).needsURI(serial: "Z"), false)

    eq("am: plain launch", amStartArgs(serial: "S", pairingURI: nil),
       ["-s", "S", "shell", "am", "start", "-n", "dev.tablet.display/.MainActivity"])
    eq("am: pairing launch goes to the protected PairingReceiverActivity as a quoted string extra, not as data", amStartArgs(serial: "S", pairingURI: "sparepane://pair?v=4&h=127.0.0.1"),
       ["-s", "S", "shell", "am", "start", "-n", "dev.tablet.display/.PairingReceiverActivity", "--es", "pairing_uri", "'sparepane://pair?v=4&h=127.0.0.1'"])

    eq("time: 300 s", formatRemaining(300), "5:00")
    eq("time: 59.2 s rounds up", formatRemaining(59.2), "1:00")
    eq("time: 9 s", formatRemaining(9), "0:09")
    eq("time: negative clamps", formatRemaining(-4), "0:00")

    // The tablet decodes `n` to at most 64 UTF-8 bytes: long / multi-byte names are cut on a character boundary.
    func decodedName(_ name: String) -> String? {
        let u = PairingURI.make(host: "127.0.0.1", port: 7070, name: name, hostKey: Data(repeating: 4, count: 65), secret: Data(repeating: 9, count: 32))
        guard let q = u.range(of: "&n=")?.upperBound, let e = u[q...].firstIndex(of: "&") else { return nil }
        return String(u[q..<e]).removingPercentEncoding
    }
    eq("name: short name unchanged", decodedName("Robert's Mac"), "Robert's Mac")
    eq("name: 64 ASCII bytes kept", decodedName(String(repeating: "a", count: 64))?.utf8.count, 64)
    eq("name: 100 ASCII bytes cut to 64", decodedName(String(repeating: "a", count: 100))?.utf8.count, 64)
    let wide = String(repeating: "é", count: 40)   // 80 bytes
    eq("name: multi-byte cut at a character (32 x 2 bytes)", decodedName(wide), String(repeating: "é", count: 32))
    eq("name: 3-byte characters never split", decodedName(String(repeating: "日", count: 30))?.utf8.count, 63)
    eq("name: emoji never split", decodedName(String(repeating: "👩‍👩‍👧", count: 5)) ?? "", String(repeating: "👩‍👩‍👧", count: 3))

    // Non-ASCII names: the link must be pure ASCII (strict percent-encoding of UTF-8); the tablet rejects raw non-ASCII bytes.
    for name in ["Café de Léonie", "日本語の Mac", "Mac 👩‍👩‍👧", "Ñandú's Mac"] {
        let u = PairingURI.make(host: "192.168.1.20", port: 7070, name: name, hostKey: Data(repeating: 4, count: 65), secret: Data(repeating: 9, count: 32))
        eq("uri: '\(name)' is encoded as pure ASCII", u.utf8.allSatisfy { $0 > 0x20 && $0 < 0x7f }, true)
        eq("uri: '\(name)' decodes back (UTF-8)", decodedName(name), PairingURI.truncatedUTF8(name, maxBytes: 64))
    }
    let encoded = PairingURI.make(host: "192.168.1.20", port: 7070, name: "é#?&=%+ x", hostKey: Data(repeating: 4, count: 65), secret: Data(repeating: 9, count: 32))
    eq("uri: reserved characters are percent-encoded", encoded.contains("&n=%C3%A9%23%3F%26%3D%25%2B%20x&"), true)

    // QR: the image decodes back to exactly the pairing URI (CoreImage detector as an independent decoder).
    let uri = PairingURI.make(host: "127.0.0.1", port: 7070, name: "My Mac", hostKey: Data(repeating: 4, count: 65), secret: Data(repeating: 9, count: 32))
    if let img = makeQRImage(uri), let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil),
       let det = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]) {
        let msgs = det.features(in: CIImage(cgImage: cg)).compactMap { ($0 as? CIQRCodeFeature)?.messageString }
        eq("qr: decodes to the pairing URI", msgs, [uri])
        eq("qr: image is square", cg.width, cg.height)
    } else { failures += 1; print("FAIL qr: could not generate/decode") }

    // Bundled APK description: version from the .info file, SHA-256 of the APK itself.
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("sparepane-selftest-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }
    let apkPath = tmp.appendingPathComponent("sparepane.apk").path
    FileManager.default.createFile(atPath: apkPath, contents: Data("abc".utf8))
    eq("bundled apk: missing .info -> nil", BundledApkFile.load(apkPath: apkPath)?.info, nil)
    FileManager.default.createFile(atPath: apkPath + ".info", contents: Data("versionCode=7\n".utf8))
    eq("bundled apk: version + sha256", BundledApkFile.load(apkPath: apkPath)?.info,
       BundledApk(versionCode: 7, sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"))

    // Integration with a fake adb (a script that logs its arguments): no real device is touched.
    let log = tmp.appendingPathComponent("adb.log").path
    let fake = tmp.appendingPathComponent("adb").path
    let script = """
    #!/bin/sh
    echo "$*" >> '\(log)'
    case "$*" in
      "devices -l") printf 'List of devices attached\nFAKE1\tdevice usb:1-1 model:SM_T535\n\n';;
      *"dumpsys package"*) printf '    versionCode=1 minSdk=30\n';;
      *" install -r "*) echo Success;;
      *"am start"*) echo "Starting: Intent";;
    esac
    exit 0
    """
    FileManager.default.createFile(atPath: fake, contents: Data(script.utf8), attributes: [.posixPermissions: 0o755])
    let suite = "dev.sparepane.selftest.\(UUID().uuidString)"
    let defs = UserDefaults(suiteName: suite)!
    defer { defs.removePersistentDomain(forName: suite) }
    let usb = UsbAutomation(port: 7099, apk: BundledApkFile.load(apkPath: apkPath), adbPath: fake, defaults: defs)   // bundled versionCode 7 > device 1
    usb.pairingURI = { "sparepane://pair?v=4&h=127.0.0.1&p=7099&n=T&k=K&s=S" }
    usb.pairedCount = { 0 }
    usb.start()
    let until = Date().addingTimeInterval(8)
    while usb.status != .ready("FAKE1") && Date() < until { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
    eq("usb: tablet becomes ready", usb.status, .ready("FAKE1"))
    usb.stop()
    RunLoop.current.run(until: Date().addingTimeInterval(0.2))   // status is published on the main queue
    eq("usb: stop reports off", usb.status, .off)
    let cmds = ((try? String(contentsOfFile: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    func idx(_ s: String) -> Int { cmds.firstIndex { $0.contains(s) } ?? -1 }
    let order = ["reverse tcp:7099 tcp:7099", "dumpsys package dev.tablet.display", "install -r", "KEYCODE_WAKEUP", "wm dismiss-keyguard", "am start", "reverse --remove tcp:7099"].map(idx)
    eq("usb: steps happen in order (reverse, version check, install, wake, keyguard, start, remove on stop)", order, order.sorted())
    eq("usb: every step ran", order.contains(-1), false)
    eq("usb: unpaired tablet gets the URI as the pairing_uri extra of the protected receiver", cmds.contains { $0.contains("-n dev.tablet.display/.PairingReceiverActivity --es pairing_uri 'sparepane://pair?v=4&h=127.0.0.1&p=7099&n=T&k=K&s=S'") }, true)
    eq("usb: the URI is never intent data", cmds.contains { $0.contains(" -d ") || $0.contains("android.intent.action.VIEW") }, false)
    eq("usb: nothing destructive (no uninstall/clear)", cmds.contains { $0.contains("uninstall") || $0.contains("pm clear") }, false)
    eq("usb: installed build is remembered per serial", defs.string(forKey: "apkSha.FAKE1"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")

    // Server.stop(): the listener goes away, open peers are cut, and the port can be bound again (app Stop -> Start).
    func canConnect(_ port: UInt16) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0); defer { close(fd) }
        var a = sockaddr_in(); a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); a.sin_family = sa_family_t(AF_INET)
        a.sin_port = port.bigEndian; a.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } } == 0
    }
    if let id = try? HostIdentity.loadOrCreate(MemoryBlobStore()), let paired = try? PairedStore(MemoryBlobStore()) {
        let auth = HostAuth(identity: id, paired: paired, secrets: PairingSecrets())
        let s1 = Server(port: 0, width: 1280, height: 800, auth: auth, stats: Stats())   // port 0, read back (no random-port collisions)
        eq("server: starts", (try? s1.start()) != nil, true)
        let p = s1.boundPort
        eq("server: port 0 reports the port it got", p != 0, true)
        eq("server: accepts connections", canConnect(p), true)
        s1.stop()
        Thread.sleep(forTimeInterval: 0.6)
        eq("server: stop closes the listener", canConnect(p), false)
        let s2 = Server(port: p, width: 1280, height: 800, auth: auth, stats: Stats())
        eq("server: the port can be bound again after stop", (try? s2.start()) != nil, true)
        s2.stop(); Thread.sleep(forTimeInterval: 0.6)
    } else { failures += 1; print("FAIL server: could not build in-memory auth") }
    return failures
}
