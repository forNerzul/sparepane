import Foundation

// T3/S7: pure logic of the menu bar app (no UI, no processes), covered by SelftestApp.swift.

enum Transport: Equatable { case usb, wifi }

/// What the menu shows as the host state. Wi-Fi arrives with T4; the model already has it.
enum HostPhase: Equatable {
    case stopped, starting, waiting
    case connected(Transport)
    case failed(String)
    var title: String {
        switch self {
        case .stopped: return L(.stopped)
        case .starting: return L(.starting)
        case .waiting: return L(.waiting)
        case .connected(.usb): return L(.connectedUsb)
        case .connected(.wifi): return L(.connectedWifi)
        case .failed(let why): return L(.failed, why)
        }
    }
}

/// Menu bar template image (bundled as Resources/<name>.png and @2x) for a host phase (S3): stopped / waiting / connected.
/// Starting counts as waiting; a failure shows as stopped (the host stopped itself).
func statusIconName(for phase: HostPhase) -> String {
    switch phase {
    case .stopped, .failed: return "menubar-stopped"
    case .starting, .waiting: return "menubar-waiting"
    case .connected: return "menubar-connected"
    }
}

struct AdbDevice: Equatable { let serial: String; let state: String }

/// Parses `adb devices -l`.
func parseAdbDevices(_ output: String) -> [AdbDevice] {
    output.split(whereSeparator: \.isNewline).compactMap { raw in
        let line = raw.trimmingCharacters(in: .whitespaces)
        if line.isEmpty || line.hasPrefix("*") || line.hasPrefix("List of") { return nil }
        let f = line.split(whereSeparator: { $0 == "\t" || $0 == " " })
        guard f.count >= 2 else { return nil }
        return AdbDevice(serial: String(f[0]), state: String(f[1]))
    }
}

/// Highest `versionCode=N` of `dumpsys package <pkg>`, nil when the package is not installed.
func parseInstalledVersionCode(_ dumpsys: String) -> Int? {
    var best: Int?
    for line in dumpsys.split(whereSeparator: \.isNewline) {
        guard let r = line.range(of: "versionCode=") else { continue }
        let digits = line[r.upperBound...].prefix(while: \.isNumber)
        if let v = Int(digits) { best = max(best ?? v, v) }
    }
    return best
}

struct BundledApk: Equatable { let versionCode: Int; let sha256: String }

func apkNeedsInstall(installedVersionCode: Int?, bundled: BundledApk, lastInstalledSha: String?) -> Bool {
    guard let installed = installedVersionCode else { return true }
    if installed != bundled.versionCode { return installed < bundled.versionCode }   // never downgrade
    return lastInstalledSha != bundled.sha256   // same version: reinstall (keeps app data) unless this exact build was installed by us
}

/// Tracks which adb serials are ready; reports appearances and disappearances between polls.
struct DeviceTracker {
    private var known: Set<String> = []
    mutating func update(ready: [String]) -> (appeared: [String], gone: [String]) {
        let now = Set(ready)
        let r = (appeared: now.subtracting(known).sorted(), gone: known.subtracting(now).sorted())
        known = now
        return r
    }
    mutating func reset() { known = [] }
}

/// Remembers which USB serials are known to be paired, so the pairing URI is only handed to new tablets.
struct UsbPairingBook {
    private(set) var pairedSerials: Set<String>
    init(pairedSerials: Set<String> = []) { self.pairedSerials = pairedSerials }
    private var pending: [String: Int] = [:]   // serial -> paired count when the URI was delivered
    private var lastCount: Int?
    func needsURI(serial: String) -> Bool { !pairedSerials.contains(serial) }
    mutating func delivered(serial: String, pairedCount: Int) {
        pending[serial] = pairedCount
        if lastCount == nil { lastCount = pairedCount }
    }
    /// Call with the current number of paired tablets; returns true when `pairedSerials` changed.
    /// A tablet counts as paired when the list grew after the URI went to it; any removal forgets everything
    /// (a redundant URI is harmless, a missing one would leave a tablet unable to pair).
    @discardableResult mutating func observe(pairedCount: Int) -> Bool {
        defer { lastCount = pairedCount }
        var changed = false
        if let last = lastCount, pairedCount < last, !pairedSerials.isEmpty { pairedSerials.removeAll(); changed = true }
        for (serial, before) in pending where pairedCount > before {
            pending[serial] = nil
            if pairedSerials.insert(serial).inserted { changed = true }
        }
        return changed
    }
}

let tabletPackage = "dev.tablet.display"
/// `adb` arguments that open the tablet app. Pairing goes to `PairingReceiverActivity`, which the tablet protects with
/// android:permission=DUMP (held by adb's shell user, not by apps): MainActivity (launcher) ignores pairing data. The URI is the string extra
/// `pairing_uri` (never intent data, which ActivityTaskManager logs), wrapped in single quotes for the device shell (base64url /
/// percent-encoded text, so only '&' needs them). Never log these arguments when a URI is present.
func amStartArgs(serial: String, pairingURI: String?) -> [String] {
    guard let uri = pairingURI else { return ["-s", serial, "shell", "am", "start", "-n", "\(tabletPackage)/.MainActivity"] }
    return ["-s", serial, "shell", "am", "start", "-n", "\(tabletPackage)/.PairingReceiverActivity", "--es", "pairing_uri", "'\(uri)'"]
}
func formatRemaining(_ seconds: TimeInterval) -> String {
    let s = max(0, Int(seconds.rounded(.up)))
    return String(format: "%d:%02d", s / 60, s % 60)
}

/// The phase the menu shows. A failure only shows while the host is stopped (it stopped itself because of it).
func hostPhase(running: Bool, connected: Bool, transport: Transport, failure: String?) -> HostPhase {
    if running { return connected ? .connected(transport) : .waiting }
    if let failure { return .failed(failure) }
    return .stopped
}

// MARK: S1 device consent

/// What the user decided about one adb device (serial). `asked` is transient (the question is on screen); only
/// `approved` and `ignored` are persisted.
enum DeviceConsent: Equatable { case unknown, asked, approved, ignored }

/// unknown → asked (first sight) → approved | ignored; the user can flip approved/ignored or forget (→ unknown, asked again).
/// Unplugging with the question unanswered returns to unknown, so the next plug asks again.
struct DeviceConsentBook {
    private var decisions: [String: DeviceConsent] = [:]   // approved / ignored only
    private var asked: Set<String> = []

    init() {}
    /// From the persisted form ("approved"/"ignored" per serial); anything else is dropped.
    init(persisted: [String: String]) {
        for (serial, v) in persisted {
            if v == "approved" { decisions[serial] = .approved } else if v == "ignored" { decisions[serial] = .ignored }
        }
    }
    var persisted: [String: String] { decisions.mapValues { $0 == .approved ? "approved" : "ignored" } }
    var decidedSerials: [String] { decisions.keys.sorted() }

    func state(of serial: String) -> DeviceConsent { decisions[serial] ?? (asked.contains(serial) ? .asked : .unknown) }
    /// The device is plugged in: true exactly when the user must now be asked (unknown → asked).
    mutating func sighted(_ serial: String) -> Bool {
        guard state(of: serial) == .unknown else { return false }
        asked.insert(serial); return true
    }
    mutating func approve(_ serial: String) { decisions[serial] = .approved; asked.remove(serial) }
    mutating func ignore(_ serial: String) { decisions[serial] = .ignored; asked.remove(serial) }
    mutating func forget(_ serial: String) { decisions[serial] = nil; asked.remove(serial) }
    mutating func unplugged(_ serial: String) { asked.remove(serial) }
    mutating func resetAsked() { asked = [] }
}

/// `-s <serial>` of an adb argument list.
func adbSerial(in args: [String]) -> String? {
    guard let i = args.firstIndex(of: "-s"), i + 1 < args.count else { return nil }
    return args[i + 1]
}

/// Whether an adb invocation may run for a device in this consent state. Default deny:
///  - read-only queries needed to show the device name (`devices`, `getprop ro.product.model`) always run;
///  - removing the `adb reverse` this app created (`reverse --remove`) runs for approved devices and after the user
///    switched one to Ignore (undoing our own change);
///  - everything else (install, reverse, am start, wake/keyguard, dumpsys, pm, push, unknown commands…) needs `approved`.
func adbCommandAllowed(_ args: [String], consent: DeviceConsent) -> Bool {
    var rest = args
    if let i = rest.firstIndex(of: "-s"), i + 1 < rest.count { rest.removeSubrange(i...(i + 1)) }
    if rest == ["devices"] || rest == ["devices", "-l"] || rest == ["shell", "getprop", "ro.product.model"] { return true }
    if rest.count >= 3, rest[0] == "reverse", rest[1] == "--remove" { return consent == .approved || consent == .ignored }
    return consent == .approved
}

/// Model name from `getprop ro.product.model` output; the serial when empty.
func cleanModelName(_ out: String, fallback: String = "") -> String {
    let m = out.trimmingCharacters(in: .whitespacesAndNewlines)
    return m.isEmpty ? fallback : m
}

/// One row of the "Dispositivos" menu.
struct DeviceInfo: Equatable { let serial: String; let model: String; let consent: DeviceConsent; let present: Bool }
