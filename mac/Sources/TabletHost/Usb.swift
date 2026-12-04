import Foundation
import CryptoKit

// T3/S7: USB automation for the menu bar app. Watches adb while the host runs; for every tablet that appears it sets up
// `adb reverse`, installs/updates the bundled APK, wakes the screen and opens the tablet app (with the pairing URI as intent
// data when this tablet is not paired yet). Nothing here is destructive: unplugging removes nothing, replugging repeats the setup.

enum Adb {
    /// $ADB, then PATH, then the usual install locations (an app launched from Finder has a minimal PATH), then the Android SDK.
    static func locate(env: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        var candidates: [String] = []
        if let a = env["ADB"], !a.isEmpty { candidates.append(a) }
        for dir in (env["PATH"] ?? "").split(separator: ":") { candidates.append("\(dir)/adb") }
        candidates += ["/opt/homebrew/bin/adb", "/usr/local/bin/adb"]
        for sdk in [env["ANDROID_HOME"], env["ANDROID_SDK_ROOT"], NSHomeDirectory() + "/Library/Android/sdk"].compactMap({ $0 }) {
            candidates.append("\(sdk)/platform-tools/adb")
        }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    struct Result { let status: Int32; let out: String }

    /// Runs adb with a timeout; output is returned, never logged (arguments may carry the pairing URI).
    static func run(_ adb: String, _ args: [String], timeout: TimeInterval = 15) -> Result {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: adb)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe; p.standardError = pipe
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return Result(status: -1, out: "\(error.localizedDescription)") }
        var data = Data()
        let reader = DispatchQueue(label: "td.adb.read")
        let done = DispatchSemaphore(value: 0)
        reader.async { data = pipe.fileHandleForReading.readDataToEndOfFile(); done.signal() }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
        p.waitUntilExit(); killer.cancel(); done.wait()
        return Result(status: p.terminationStatus, out: String(decoding: data, as: UTF8.self))
    }
}

/// Where the bundled APK lives (Resources/sparepane.apk, plus its version/hash in Resources/sparepane.apk.info).
struct BundledApkFile {
    let path: String
    let info: BundledApk

    static func load(bundle: Bundle = .main) -> BundledApkFile? {
        guard let apk = bundle.path(forResource: "sparepane", ofType: "apk") else { return nil }
        return load(apkPath: apk)
    }

    static func load(apkPath apk: String) -> BundledApkFile? {
        guard let infoText = try? String(contentsOfFile: apk + ".info", encoding: .utf8) else { return nil }
        var version: Int?
        for line in infoText.split(whereSeparator: \.isNewline) where line.hasPrefix("versionCode=") { version = Int(line.dropFirst("versionCode=".count)) }
        guard let version, let data = FileManager.default.contents(atPath: apk) else { return nil }
        let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return BundledApkFile(path: apk, info: BundledApk(versionCode: version, sha256: sha))
    }
}

enum UsbStatus: Equatable {
    case off                          // host stopped / automation disabled
    case adbMissing
    case noDevice
    case unauthorized                 // a device is listed but USB debugging was not allowed on it
    case settingUp(String)
    case ready(String)
    case problem(String)

    var text: String {
        switch self {
        case .off: return ""
        case .adbMissing: return "USB: adb not found. Install Android platform-tools (brew install android-platform-tools)"
        case .noDevice: return "USB: no tablet (plug it in with USB debugging on)"
        case .unauthorized: return "USB: allow USB debugging on the tablet"
        case .settingUp: return "USB: setting up the tablet…"
        case .ready: return "USB: tablet ready"
        case .problem(let m): return "USB: \(m)"
        }
    }
}

final class UsbAutomation {
    private let port: UInt16
    private let queue = DispatchQueue(label: "td.usb")
    private var timer: DispatchSourceTimer?
    private var tracker = DeviceTracker()
    private var handled: [String] = []             // serials with an adb reverse we created
    private var book: UsbPairingBook
    private let defaults: UserDefaults
    private let adbPath: String?   // test override; nil = locate
    private let apk: BundledApkFile?
    private var statuses: [String: UsbStatus] = [:]
    private var lastListStatus: UsbStatus = .noDevice

    /// Returns a fresh pairing URI (issues a single-use secret) / the number of paired tablets. Called on the USB queue: must be thread-safe
    /// (PairingSecrets and PairedStore are lock-guarded).
    var pairingURI: (() -> String)?
    var pairedCount: (() -> Int)?
    /// Main thread.
    var onStatus: ((UsbStatus) -> Void)?
    private(set) var status: UsbStatus = .off

    init(port: UInt16, apk: BundledApkFile? = BundledApkFile.load(), adbPath: String? = nil, defaults: UserDefaults = .standard) {
        self.port = port
        self.apk = apk
        self.adbPath = adbPath
        self.defaults = defaults
        book = UsbPairingBook(pairedSerials: Set(defaults.stringArray(forKey: "usbPairedSerials") ?? []))
    }

    private func locateAdb() -> String? { adbPath ?? Adb.locate() }

    var hasBundledApk: Bool { apk != nil }

    func start() {
        queue.async { [self] in
            guard timer == nil else { return }
            tracker.reset(); statuses = [:]
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now(), repeating: 2)   // adb devices every ~2 s
            t.setEventHandler { [weak self] in self?.poll() }
            t.resume(); timer = t
        }
    }

    /// Stops watching and removes the reverse tunnels this app created (the host is going away).
    func stop() {
        queue.sync {
            timer?.cancel(); timer = nil
            if let adb = locateAdb() {
                for s in handled { _ = Adb.run(adb, ["-s", s, "reverse", "--remove", "tcp:\(port)"], timeout: 5) }
            }
            handled = []; tracker.reset(); statuses = [:]
        }
        publish(.off)
    }

    private func publish(_ s: UsbStatus) {
        DispatchQueue.main.async { [self] in status = s; onStatus?(s) }
    }

    private func poll() {
        guard let adb = locateAdb() else { return publish(.adbMissing) }
        let r = Adb.run(adb, ["devices", "-l"])
        guard r.status == 0 else { return publish(.problem("adb failed (\(r.out.split(separator: "\n").last.map(String.init) ?? "no output"))")) }
        let devices = parseAdbDevices(r.out).filter { !$0.serial.hasPrefix("emulator-") }
        let ready = devices.filter { $0.state == "device" }.map(\.serial)
        let (appeared, gone) = tracker.update(ready: ready)
        for s in gone { statuses[s] = nil; handled.removeAll { $0 == s } }
        let observed = pairedCount?() ?? 0
        if book.observe(pairedCount: observed) { defaults.set(Array(book.pairedSerials), forKey: "usbPairedSerials") }
        for s in appeared {
            publish(.settingUp(s))
            statuses[s] = setup(adb, serial: s)
        }
        if let first = ready.first, let st = statuses[first] { publish(st) }
        else if ready.isEmpty { publish(devices.contains { $0.state == "unauthorized" } ? .unauthorized : .noDevice) }
    }

    private func setup(_ adb: String, serial: String) -> UsbStatus {
        let r = Adb.run(adb, ["-s", serial, "reverse", "tcp:\(port)", "tcp:\(port)"])
        guard r.status == 0 else { return .problem("adb reverse failed: \(r.out.trimmingCharacters(in: .whitespacesAndNewlines))") }
        handled.append(serial)

        if let apk {
            let dump = Adb.run(adb, ["-s", serial, "shell", "dumpsys", "package", tabletPackage])
            let installed = parseInstalledVersionCode(dump.out)
            if apkNeedsInstall(installedVersionCode: installed, bundled: apk.info, lastInstalledSha: defaults.string(forKey: "apkSha.\(serial)")) {
                // `install -r` keeps the app's data (its identity and pinned host); it is never uninstalled automatically.
                let i = Adb.run(adb, ["-s", serial, "install", "-r", apk.path], timeout: 180)
                guard i.status == 0, i.out.contains("Success") else {
                    return .problem("APK install failed: \(i.out.split(separator: "\n").last.map(String.init) ?? "no output")")
                }
                defaults.set(apk.info.sha256, forKey: "apkSha.\(serial)")
            }
        } else if parseInstalledVersionCode(Adb.run(adb, ["-s", serial, "shell", "dumpsys", "package", tabletPackage]).out) == nil {
            return .problem("tablet app is not installed and this build has no APK bundled")
        }

        // The tablet only streams while its screen is on and unlocked.
        _ = Adb.run(adb, ["-s", serial, "shell", "input", "keyevent", "KEYCODE_WAKEUP"])
        _ = Adb.run(adb, ["-s", serial, "shell", "wm", "dismiss-keyguard"])
        Thread.sleep(forTimeInterval: 0.5)

        var uri: String?
        if book.needsURI(serial: serial) {
            uri = pairingURI?()
            book.delivered(serial: serial, pairedCount: pairedCount?() ?? 0)
        }
        let a = Adb.run(adb, amStartArgs(serial: serial, pairingURI: uri))
        guard a.status == 0, !a.out.contains("Error") else {
            return .problem("could not open the tablet app: \(a.out.split(separator: "\n").last.map(String.init) ?? "")")
        }
        return .ready(serial)
    }
}
