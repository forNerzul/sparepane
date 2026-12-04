import Foundation
import CryptoKit

// T3/S7: USB automation for the menu bar app. Watches adb while the host runs; for every device the user APPROVED it sets up
// `adb reverse`, installs/updates the bundled APK, wakes the screen and opens the app (with the pairing URI as a string extra
// when this device is not paired yet). Nothing here is destructive: unplugging removes nothing, replugging repeats the setup.
// S1: a device the user has not approved (first sight, ignored, forgotten) only ever gets read-only queries (`devices -l`,
// `getprop ro.product.model`, to show its name). Every adb call goes through `UsbAutomation.adb(...)`, which enforces that by
// default-deny (adbCommandAllowed), so no code path can touch an unapproved device by accident.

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
    case consent(String)              // a device (model) is waiting for the user's Usar / Ignorar
    case ignoredOnly                  // only devices the user chose to ignore are plugged in

    var text: String {
        switch self {
        case .off: return ""
        case .adbMissing: return L(.usbAdbMissing)
        case .noDevice: return L(.usbNoDevice)
        case .unauthorized: return L(.usbUnauthorized)
        case .settingUp: return L(.usbSettingUp)
        case .ready: return L(.usbReady)
        case .problem(let m): return L(.usbProblem, m)
        case .consent(let model): return L(.usbConsent, model)
        case .ignoredOnly: return L(.usbIgnoredOnly)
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
    private var consent: DeviceConsentBook
    private var models: [String: String]                // serial -> model (persisted for the Dispositivos list)
    private var present: [String] = []                  // ready serials of the last poll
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
    /// Main thread: the Dispositivos list changed (a device appeared/left, a decision was made).
    var onDevices: (([DeviceInfo]) -> Void)?
    private(set) var devices: [DeviceInfo] = []
    private(set) var status: UsbStatus = .off

    init(port: UInt16, apk: BundledApkFile? = BundledApkFile.load(), adbPath: String? = nil, defaults: UserDefaults = .standard) {
        self.port = port
        self.apk = apk
        self.adbPath = adbPath
        self.defaults = defaults
        book = UsbPairingBook(pairedSerials: Set(defaults.stringArray(forKey: "usbPairedSerials") ?? []))
        consent = DeviceConsentBook(persisted: defaults.dictionary(forKey: "deviceConsent") as? [String: String] ?? [:])
        models = defaults.dictionary(forKey: "deviceModels") as? [String: String] ?? [:]
        devices = makeDeviceList()
    }

    private func makeDeviceList() -> [DeviceInfo] {
        let serials = Set(consent.decidedSerials).union(present)
        return serials.sorted().map { DeviceInfo(serial: $0, model: models[$0] ?? $0, consent: consent.state(of: $0), present: present.contains($0)) }
    }

    /// Every adb call: refuses (without running adb) what the device's consent state does not allow.
    private func adb(_ path: String, _ args: [String], timeout: TimeInterval = 15) -> Adb.Result {
        let serial = adbSerial(in: args)
        guard adbCommandAllowed(args, consent: serial.map { consent.state(of: $0) } ?? .unknown) else {
            return Adb.Result(status: -2, out: "blocked: device not approved")
        }
        return Adb.run(path, args, timeout: timeout)
    }

    private func publishDevices() {
        let list = makeDeviceList()
        DispatchQueue.main.async { [self] in
            guard list != devices else { return }
            devices = list; onDevices?(list)
        }
    }

    /// The user's answer from the menu (any thread). Persisted per serial; takes effect right away if the host is running.
    enum Decision { case approved, ignored, forget }
    func decide(serial: String, _ d: Decision) {
        queue.async { [self] in
            switch d {
            case .approved: consent.approve(serial)
            case .ignored: consent.ignore(serial)
            case .forget: consent.forget(serial)
            }
            defaults.set(consent.persisted, forKey: "deviceConsent")
            if timer != nil { poll() } else { publishDevices() }
        }
    }

    private func locateAdb() -> String? { adbPath ?? Adb.locate() }

    var hasBundledApk: Bool { apk != nil }

    func start() {
        queue.async { [self] in
            guard timer == nil else { return }
            tracker.reset(); statuses = [:]; consent.resetAsked()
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
                for s in handled { _ = self.adb(adb, ["-s", s, "reverse", "--remove", "tcp:\(port)"], timeout: 5) }
            }
            handled = []; tracker.reset(); statuses = [:]; present = []; consent.resetAsked()
        }
        publishDevices()
        publish(.off)
    }

    private func publish(_ s: UsbStatus) {
        DispatchQueue.main.async { [self] in status = s; onStatus?(s) }
    }

    private func poll() {
        guard let adbPath = locateAdb() else { return publish(.adbMissing) }
        let r = Adb.run(adbPath, ["devices", "-l"])
        guard r.status == 0 else { return publish(.problem(L(.usbAdbFailed, r.out.split(separator: "\n").last.map(String.init) ?? L(.noOutput)))) }
        let devs = parseAdbDevices(r.out).filter { !$0.serial.hasPrefix("emulator-") }
        let ready = devs.filter { $0.state == "device" }.map(\.serial)
        let (_, gone) = tracker.update(ready: ready)
        for s in gone { statuses[s] = nil; handled.removeAll { $0 == s }; consent.unplugged(s) }
        present = ready
        let observed = pairedCount?() ?? 0
        if book.observe(pairedCount: observed) { defaults.set(Array(book.pairedSerials), forKey: "usbPairedSerials") }

        // S1: read-only name lookup, then the question for devices nobody has decided about yet.
        var modelsChanged = false
        for s in ready where models[s] == nil || consent.state(of: s) == .unknown {
            if models[s] == nil {
                let m = adb(adbPath, ["-s", s, "shell", "getprop", "ro.product.model"], timeout: 5)
                models[s] = cleanModelName(m.status == 0 ? m.out : "", fallback: s); modelsChanged = true
            }
            _ = consent.sighted(s)
        }
        if modelsChanged { defaults.set(models, forKey: "deviceModels") }

        // Only approved devices are set up; a device switched to Ignorar loses the reverse this app created.
        for s in ready {
            switch consent.state(of: s) {
            case .approved where statuses[s] == nil:
                publish(.settingUp(s))
                statuses[s] = setup(adbPath, serial: s)
            case .approved: break
            default:
                if handled.contains(s) {
                    _ = adb(adbPath, ["-s", s, "reverse", "--remove", "tcp:\(port)"], timeout: 5)
                    handled.removeAll { $0 == s }
                }
                statuses[s] = nil
            }
        }
        publishDevices()
        if let first = ready.first(where: { consent.state(of: $0) == .approved }), let st = statuses[first] { publish(st) }
        else if let asked = ready.first(where: { consent.state(of: $0) == .asked }) { publish(.consent(models[asked] ?? asked)) }
        else if !ready.isEmpty { publish(.ignoredOnly) }
        else { publish(devs.contains { $0.state == "unauthorized" } ? .unauthorized : .noDevice) }
    }

    private func setup(_ adb: String, serial: String) -> UsbStatus {
        let r = self.adb(adb, ["-s", serial, "reverse", "tcp:\(port)", "tcp:\(port)"])
        guard r.status == 0 else { return .problem(L(.usbReverseFailed, r.out.trimmingCharacters(in: .whitespacesAndNewlines))) }
        handled.append(serial)

        if let apk {
            let dump = self.adb(adb, ["-s", serial, "shell", "dumpsys", "package", tabletPackage])
            let installed = parseInstalledVersionCode(dump.out)
            if apkNeedsInstall(installedVersionCode: installed, bundled: apk.info, lastInstalledSha: defaults.string(forKey: "apkSha.\(serial)")) {
                // `install -r` keeps the app's data (its identity and pinned host); it is never uninstalled automatically.
                let i = self.adb(adb, ["-s", serial, "install", "-r", apk.path], timeout: 180)
                guard i.status == 0, i.out.contains("Success") else {
                    return .problem(L(.usbInstallFailed, i.out.split(separator: "\n").last.map(String.init) ?? L(.noOutput)))
                }
                defaults.set(apk.info.sha256, forKey: "apkSha.\(serial)")
            }
        } else if parseInstalledVersionCode(self.adb(adb, ["-s", serial, "shell", "dumpsys", "package", tabletPackage]).out) == nil {
            return .problem(L(.usbNoApkNotInstalled))
        }

        // The tablet only streams while its screen is on and unlocked.
        _ = self.adb(adb, ["-s", serial, "shell", "input", "keyevent", "KEYCODE_WAKEUP"])
        _ = self.adb(adb, ["-s", serial, "shell", "wm", "dismiss-keyguard"])
        Thread.sleep(forTimeInterval: 0.5)

        var uri: String?
        if book.needsURI(serial: serial) {
            uri = pairingURI?()
            book.delivered(serial: serial, pairedCount: pairedCount?() ?? 0)
        }
        let a = self.adb(adb, amStartArgs(serial: serial, pairingURI: uri))
        guard a.status == 0, !a.out.contains("Error") else {
            return .problem(L(.usbOpenFailed, a.out.split(separator: "\n").last.map(String.init) ?? ""))
        }
        return .ready(serial)
    }
}
