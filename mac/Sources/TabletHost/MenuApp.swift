import AppKit
import ApplicationServices
import ServiceManagement

// T3/S7: the menu bar app (app mode of the host binary). AppKit NSStatusItem + NSMenu: no Dock icon (LSUIElement in the bundle,
// and .accessory activation policy for `--app` runs outside a bundle). It owns the host lifecycle in-process via HostRuntime.

/// True for `Sparepane.app` launches and for `--app`.
var appModeRequested: Bool {
    CommandLine.arguments.contains("--app") || Bundle.main.bundlePath.hasSuffix(".app")
}

func runMenuBarApp() -> Never {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = AppController()
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }
    exit(0)
}

final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let env = ProcessInfo.processInfo.environment
    private let port: UInt16
    private var auth: HostAuth?
    private var authError: String?
    private var runtime: HostRuntime?
    private var usb: UsbAutomation?
    private var failure: String?
    private var usbStatus: UsbStatus = .off
    private var deviceList: [DeviceInfo] = []
    private var snapshot: StatsSnapshot?
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private var refreshTimer: Timer?
    private var pairingWindow: PairingWindowController?
    private var signalSources: [DispatchSourceSignal] = []

    // Menu items updated in place while the menu is open.
    private let stateItem = NSMenuItem(), tabletItem = NSMenuItem(), usbItem = NSMenuItem(), wifiItem = NSMenuItem(), wifiToggleItem = NSMenuItem()
    private let hidpiItem = NSMenuItem(), hidpiMenu = NSMenu()
    private let hidpiModes: [(HiDPIMode, Str)] = [(.auto, .hidpiAuto), (.on, .hidpiOn), (.off, .hidpiOff)]
    private let videoItem = NSMenuItem(), pointerItem = NSMenuItem()
    private let toggleItem = NSMenuItem(), pairItem = NSMenuItem(), pairedItem = NSMenuItem()
    private let screenItem = NSMenuItem(), axItem = NSMenuItem(), loginItem = NSMenuItem(), quitItem = NSMenuItem()
    private let pairedMenu = NSMenu()
    private let devicesItem = NSMenuItem(), devicesMenu = NSMenu()
    private var consentItems: [NSMenuItem] = []   // the open questions, shown at the top of the menu
    private var consentKey = ""
    private var devicesKey = ""
    private let sepPermissions = NSMenuItem.separator()

    override init() {
        port = UInt16(ProcessInfo.processInfo.environment["TD_PORT"] ?? "") ?? 7070
        super.init()
    }

    // MARK: lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        loadAuth()
        buildMenu()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.menu = menu
        for sig in [SIGINT, SIGTERM] {
            signal(sig, SIG_IGN)
            let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            s.setEventHandler { NSApp.terminate(nil) }
            s.resume(); signalSources.append(s)
        }
        refresh()
        print("[app] menu bar app ready (port \(port))")
        if env["TD_APP_AUTOSTART"] != nil { toggleHost() }
        // Diagnostics: TD_APP_DEMO=<png path> runs start -> pair window (PNG) -> stop -> start, so the states show up in the TD_APP_DUMP_MENU output.
        if let png = env["TD_APP_DEMO"] {
            func at(_ s: Double, _ f: @escaping () -> Void) { DispatchQueue.main.asyncAfter(deadline: .now() + s, execute: f) }
            at(0.5) { self.toggleHost() }
            at(3) { self.showPairing(); at(0.5) { self.pairingWindow?.snapshotPNG(to: png); print("[demo] pairing window: \(self.pairingWindow?.timeText ?? "?")") } }
            at(6) { self.toggleHost() }
            at(8) { self.toggleHost() }
            at(11) { NSApp.terminate(nil) }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        usb?.stop()
        runtime?.stop()   // releases a held mouse button and removes the virtual display
        return .terminateNow
    }

    /// Identity and paired list from the login Keychain (same stores and fail-closed behavior as the CLI host).
    private func loadAuth() {
        if auth != nil { return }
        do {
            let service = env["TD_KEYCHAIN_SERVICE"] ?? KeychainBlobStore.defaultService
            let inMemory = env["TD_IDENTITY_MEMORY"] != nil   // tests only
            func store(_ account: String) -> BlobStore { inMemory ? MemoryBlobStore() : KeychainBlobStore(service: service, account: account) }
            let identity = try HostIdentity.loadOrCreate(store("identity-p256"))
            let paired = try PairedStore(store("paired-clients"))
            let a = HostAuth(identity: identity, paired: paired, secrets: PairingSecrets())
            auth = a; authError = nil
            let rt = HostRuntime(port: port, auth: a, wifiEnabled: wifiPreference, hidpiMode: hidpiCurrent)
            rt.onChange = { [weak self] in self?.refresh() }
            rt.onStats = { [weak self] s in self?.snapshot = s; self?.refreshStats() }
            rt.onFailure = { [weak self] m in self?.hostFailed(m) }
            runtime = rt
            if env["TD_APP_NO_ADB"] == nil {
                // TD_APP_DEFAULTS_SUITE: diagnostics only, keeps device decisions out of the real preferences.
                let defs = env["TD_APP_DEFAULTS_SUITE"].flatMap { UserDefaults(suiteName: $0) } ?? .standard
                let u = UsbAutomation(port: port, defaults: defs)
                deviceList = u.devices
                u.onDevices = { [weak self] l in self?.deviceList = l; self?.refresh() }
                u.pairingURI = { [weak self] in self?.makePairingURI() ?? "" }
                u.pairedCount = { a.paired.list.count }
                u.onStatus = { [weak self] s in self?.usbStatus = s; self?.refresh() }
                usb = u
            }
        } catch {
            authError = "\(error.localizedDescription) (login Keychain, service \(env["TD_KEYCHAIN_SERVICE"] ?? KeychainBlobStore.defaultService))"
        }
    }

    // MARK: Wi-Fi preference

    /// "Allow Wi-Fi connections": persisted, on by default (the Wi-Fi listener only exists while the host runs, only on LAN
    /// addresses and only admits paired tablets). TD_WIFI=0/1 overrides it for diagnostics without changing the saved value.
    private static let wifiKey = "wifiEnabled"
    private var wifiPreference: Bool {
        if let v = env["TD_WIFI"] { return v != "0" }
        return UserDefaults.standard.object(forKey: AppController.wifiKey) as? Bool ?? true
    }

    /// HiDPI mode: persisted ("auto" | "on" | "off", default auto). TD_HIDPI overrides it (invalid -> warning and auto) without saving.
    private static let hidpiKey = "hidpiMode"
    private var hidpiPreference: HiDPIMode {
        let e = HiDPIMode.fromEnv(env["TD_HIDPI"])
        if let w = e.warning { print("[app] \(w)") }
        if let m = e.mode { return m }
        return UserDefaults.standard.string(forKey: AppController.hidpiKey).flatMap(HiDPIMode.init(rawValue:)) ?? .auto
    }
    private lazy var hidpiCurrent: HiDPIMode = hidpiPreference

    @objc private func chooseHiDPI(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let m = HiDPIMode(rawValue: raw), m != hidpiCurrent else { return }
        hidpiCurrent = m
        UserDefaults.standard.set(m.rawValue, forKey: AppController.hidpiKey)
        runtime?.setHiDPIMode(m)
        refresh()
    }

    @objc private func toggleWifi() {
        let on = !(runtime?.wifiEnabled ?? wifiPreference)
        UserDefaults.standard.set(on, forKey: AppController.wifiKey)
        runtime?.setWifiEnabled(on)
        refresh()
    }

    // MARK: actions

    /// h = the best LAN IPv4 while Wi-Fi is allowed (the tablet keeps it as its fallback address), else the USB endpoint 127.0.0.1.
    private func makePairingURI() -> String {
        guard let auth else { return "" }
        return PairingURI.make(host: runtime?.pairingHost ?? "127.0.0.1", port: port, name: Host.current().localizedName ?? "Mac",
                               hostKey: auth.identity.publicKey, secret: auth.secrets.issue())
    }

    @objc private func toggleHostFromMenu() { toggleHost() }

    /// True while a start runs in the background (ignore further clicks until it finishes).
    private var starting = false

    @objc private func toggleHost() {
        guard !starting else { return }
        loadAuth()
        guard let runtime else { failure = authError; refresh(); return }
        if runtime.isRunning {
            usb?.stop()
            runtime.stop()
            pairingWindow?.close()
            snapshot = nil
        } else {
            // Start off the main thread: macOS brings the new virtual display online only while the main thread is free, so a
            // start that blocks it (as a menu click did) never sees the display and fails with "current mode none".
            failure = nil
            starting = true
            refresh()
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                var err: String?
                do { try runtime.start() } catch { err = error.localizedDescription }
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.starting = false
                    if let err { self.failure = err } else { self.usb?.start() }
                    self.refresh()
                }
            }
            return
        }
        refresh()
    }

    private func hostFailed(_ message: String) {
        usb?.stop()
        pairingWindow?.close()
        snapshot = nil
        failure = message
        refresh()
    }

    @objc private func showPairing() {
        guard runtime?.isRunning == true else { return }
        if pairingWindow == nil {
            pairingWindow = PairingWindowController(lifetime: PairingSecrets.lifetime,
                                                    fingerprint: auth.map { fingerprintDisplay($0.identity.publicKey) } ?? "",
                                                    wifiNote: { [weak self] in (self?.runtime?.wifiEnabled ?? true) ? "" : L(.wifiOffNote) }) { [weak self] in self?.makePairingURI() ?? "" }
        }
        pairingWindow?.show()
    }

    @objc private func removePaired(_ sender: NSMenuItem) {
        guard let auth, let key = sender.representedObject as? String, let raw = base64urlDecode(key) else { return }
        let label = auth.paired.list.first { $0.key == key }?.label ?? L(.thisScreen)
        let alert = NSAlert()
        alert.messageText = L(.removeTitle, label)
        alert.informativeText = L(.removeInfo)
        alert.addButton(withTitle: L(.remove)); alert.addButton(withTitle: L(.cancel))
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do { try auth.paired.remove(key: raw) } catch {
            let e = NSAlert(); e.messageText = L(.removeFailed); e.informativeText = error.localizedDescription; e.runModal()
        }
        refresh()
    }

    @objc private func openScreenRecording() { openSettings("Privacy_ScreenCapture") }
    @objc private func openAccessibility() { openSettings("Privacy_Accessibility") }
    private func openSettings(_ pane: String) {
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") { NSWorkspace.shared.open(u) }
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() } else { try SMAppService.mainApp.register() }
        } catch {
            let a = NSAlert()
            a.messageText = L(.loginFailed)
            a.informativeText = L(.loginFailedInfo, error.localizedDescription)
            NSApp.activate(ignoringOtherApps: true); a.runModal()
        }
        refresh()
    }

    @objc private func quit() { NSApp.terminate(nil) }

    // MARK: menu

    private func buildMenu() {
        for i in [stateItem, tabletItem, usbItem, wifiItem, videoItem, pointerItem] { i.isEnabled = false }
        wifiToggleItem.title = L(.allowWifi); wifiToggleItem.action = #selector(toggleWifi); wifiToggleItem.target = self
        hidpiItem.title = L(.hidpiMenu); hidpiItem.submenu = hidpiMenu
        for (m, k) in hidpiModes {
            let it = NSMenuItem(title: L(k), action: #selector(chooseHiDPI(_:)), keyEquivalent: "")
            it.target = self; it.representedObject = m.rawValue; hidpiMenu.addItem(it)
        }
        toggleItem.action = #selector(toggleHostFromMenu); toggleItem.target = self
        pairItem.title = L(.pairScreen); pairItem.action = #selector(showPairing); pairItem.target = self
        pairedItem.title = L(.pairedScreens); pairedItem.submenu = pairedMenu
        devicesItem.title = L(.devices); devicesItem.submenu = devicesMenu; devicesMenu.autoenablesItems = false
        screenItem.title = L(.grantScreenRecording); screenItem.action = #selector(openScreenRecording); screenItem.target = self
        axItem.title = L(.grantAccessibility); axItem.action = #selector(openAccessibility); axItem.target = self
        loginItem.title = L(.openAtLogin); loginItem.action = #selector(toggleLogin); loginItem.target = self
        quitItem.title = L(.quit); quitItem.action = #selector(quit); quitItem.target = self; quitItem.keyEquivalent = "q"
        menu.delegate = self
        menu.autoenablesItems = false
        for i in [stateItem, tabletItem, usbItem, wifiItem, videoItem, pointerItem, .separator(), toggleItem, pairItem, wifiToggleItem, hidpiItem, pairedItem, devicesItem,
                  sepPermissions, screenItem, axItem, .separator(), loginItem, .separator(), quitItem] { menu.addItem(i) }
    }

    func menuWillOpen(_ menu: NSMenu) {
        refresh()
        refreshTimer?.invalidate()
        // Common modes: a plain timer does not fire while a menu is tracking.
        refreshTimer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.refresh() }
        RunLoop.main.add(refreshTimer!, forMode: .common)
    }
    func menuDidClose(_ menu: NSMenu) { refreshTimer?.invalidate(); refreshTimer = nil }

    private var phase: HostPhase {
        hostPhase(running: runtime?.isRunning ?? false, connected: runtime?.connected ?? false,
                  transport: runtime?.transport ?? .usb, failure: failure ?? authError)
    }

    private func refreshStats() {
        if let s = snapshot, runtime?.connected == true {
            videoItem.title = L(.videoStats, s.sentFps, s.videoLatencyMs)
            pointerItem.title = L(.pointerStats, s.cursorPerSec)
            videoItem.isHidden = false; pointerItem.isHidden = false
        } else { videoItem.isHidden = true; pointerItem.isHidden = true }
    }

    /// Updates every item from the current state (cheap; also called once a second while the menu is open).
    func refresh() {
        let p = phase
        let running = runtime?.isRunning ?? false
        stateItem.title = p.title
        if let button = statusItem?.button {
            let a11y = "Sparepane: \(p.title)"
            // Bundled template images (S3, design/icons/menubar, 1x + @2x); outside the app bundle (CLI/dev) fall back to a system symbol.
            let img: NSImage?
            if let t = NSImage(named: statusIconName(for: p)) { img = t; t.accessibilityDescription = a11y }
            else { img = NSImage(systemSymbolName: "ipad.landscape", accessibilityDescription: a11y) }
            img?.isTemplate = true
            button.image = img
            button.appearsDisabled = !running
            button.toolTip = "Sparepane: \(p.title)"
            // A pending device question: a "!" next to the icon (no sound, no focus change), the question sits at the top of the menu.
            button.title = deviceList.contains { $0.consent == .asked && $0.present } ? " !" : ""
            button.imagePosition = button.title.isEmpty ? .imageOnly : .imageLeft
        }
        if let label = runtime?.connectedLabel, case .connected = p {
            tabletItem.title = L(.screenLabel, label); tabletItem.isHidden = false
        } else { tabletItem.isHidden = true }
        let u = running ? usbStatus.text : ""
        usbItem.title = u; usbItem.isHidden = u.isEmpty
        if running, let usb, !usb.hasBundledApk, usbStatus == .noDevice { usbItem.title = u + L(.usbNoApkHint) }
        wifiItem.title = localizedWifiStatus(runtime?.wifiStatusText ?? ""); wifiItem.isHidden = !running
        wifiToggleItem.state = (runtime?.wifiEnabled ?? wifiPreference) ? .on : .off
        for it in hidpiMenu.items { it.state = (it.representedObject as? String) == hidpiCurrent.rawValue ? .on : .off }
        refreshStats()
        toggleItem.title = running ? L(.stop) : L(.start)
        toggleItem.isEnabled = true
        pairItem.isEnabled = running
        pairItem.title = running ? L(.pairScreen) : L(.pairScreenStartFirst)
        rebuildPaired()
        rebuildDevices()

        // Permissions: only what is missing, each with a button to the right System Settings pane.
        let screenOK = CGPreflightScreenCaptureAccess(), axOK = AXIsProcessTrusted()
        screenItem.isHidden = screenOK; axItem.isHidden = axOK; sepPermissions.isHidden = screenOK && axOK
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
        if env["TD_APP_DUMP_MENU"] != nil { dumpMenu() }
    }

    /// Diagnostics (TD_APP_DUMP_MENU=1): prints the visible menu whenever it changes, so states can be checked without clicking.
    private var lastDump = ""
    private func dumpMenu() {
        func line(_ i: NSMenuItem, _ indent: String) -> [String] {
            if i.isSeparatorItem { return ["\(indent)----"] }
            var out = ["\(indent)[\(i.isEnabled ? (i.state == .on ? "x" : " ") : "-")] \(i.title)"]
            if let sub = i.submenu { for c in sub.items { out += line(c, indent + "      ") } }
            return out
        }
        let d = menu.items.filter { !$0.isHidden }.flatMap { line($0, "  ") }.joined(separator: "\n")
        let attn = statusItem?.button?.title ?? ""
        let iconName = (statusItem?.button?.image?.name()).map { " [\($0)\(statusItem?.button?.image?.isTemplate == true ? ", template" : "")]" } ?? " [no image]"
        let full = "icon: \(statusItem?.button?.toolTip ?? "-")\(iconName)\(attn)\n\(d)"
        if full != lastDump { lastDump = full; print("[menu] \(full)") }
    }

    private func rebuildPaired() {
        let list = auth?.paired.list ?? []
        let key = list.map(\.key).joined(separator: ",")
        if pairedMenu.items.map({ ($0.representedObject as? String) ?? "" }).joined(separator: ",") == key && !list.isEmpty { return }
        pairedMenu.removeAllItems()
        if list.isEmpty {
            let none = NSMenuItem(title: L(.noPairedScreens), action: nil, keyEquivalent: ""); none.isEnabled = false
            pairedMenu.addItem(none)
        }
        for c in list {
            let it = NSMenuItem(title: L(.removePairedItem, c.label, String(c.paired.prefix(10))), action: #selector(removePaired(_:)), keyEquivalent: "")
            it.target = self; it.representedObject = c.key
            pairedMenu.addItem(it)
        }
        pairedItem.title = list.isEmpty ? L(.pairedScreens) : L(.pairedScreensCount, list.count)
    }

    // MARK: S1 device consent UI
    //
    // Choice: a highlighted question at the TOP of the menu (header + "Usar" / "Ignorar") plus a " !" next to the menu bar icon,
    // not an NSAlert. A modal alert would steal focus from whatever the user is typing in the moment they plug a phone in (and
    // a menu bar app has no window to anchor it to), and plugging happens often. The safe default (nothing is touched until the
    // user answers) makes it fine for the question to wait until the menu is opened. All known devices live in "Dispositivos",
    // each with Usar / Ignorar (checkmark = current decision) and Olvidar.

    @objc private func decide(_ sender: NSMenuItem) {
        guard let d = sender.representedObject as? [String: String], let serial = d["serial"], let what = d["do"] else { return }
        switch what {
        case "use": usb?.decide(serial: serial, .approved)
        case "ignore": usb?.decide(serial: serial, .ignored)
        default: usb?.decide(serial: serial, .forget)
        }
    }

    private func decisionItem(_ title: String, _ serial: String, _ what: String, checked: Bool = false) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: #selector(decide(_:)), keyEquivalent: "")
        it.target = self; it.representedObject = ["serial": serial, "do": what]; it.state = checked ? .on : .off
        return it
    }

    private func rebuildDevices() {
        // Open questions (device plugged in, not decided), on top.
        let asked = deviceList.filter { $0.consent == .asked && $0.present }
        let ck = asked.map { "\($0.serial)|\($0.model)" }.joined(separator: ",") + "/" + Loc.current.description
        if ck != consentKey {
            consentKey = ck
            for i in consentItems { menu.removeItem(i) }
            consentItems = []
            var at = 0
            for dev in asked {
                let q = NSMenuItem(title: L(.consentQuestion, dev.model), action: nil, keyEquivalent: "")
                q.isEnabled = false
                q.attributedTitle = NSAttributedString(string: q.title, attributes: [.font: NSFont.menuFont(ofSize: 0).withWeight(.semibold)])
                let items = [q, decisionItem(L(.use), dev.serial, "use"), decisionItem(L(.ignore), dev.serial, "ignore"), NSMenuItem.separator()]
                for it in items { menu.insertItem(it, at: at); at += 1; consentItems.append(it) }
            }
        }
        // The Dispositivos list.
        let key = deviceList.map { "\($0.serial)|\($0.model)|\($0.consent)|\($0.present)" }.joined(separator: ",")
        if key == devicesKey { return }
        devicesKey = key
        devicesMenu.removeAllItems()
        if deviceList.isEmpty {
            let none = NSMenuItem(title: L(.noDevices), action: nil, keyEquivalent: ""); none.isEnabled = false
            devicesMenu.addItem(none)
        }
        for dev in deviceList {
            let status: String
            switch dev.consent {
            case .approved: status = L(.deviceUsing)
            case .ignored: status = L(.deviceIgnored)
            case .asked, .unknown: status = L(.deviceUndecided)
            }
            let it = NSMenuItem(title: "\(dev.model) — \(status)" + (dev.present ? " (\(L(.deviceConnectedSuffix)))" : ""), action: nil, keyEquivalent: "")
            let sub = NSMenu()
            sub.autoenablesItems = false
            sub.addItem(decisionItem(L(.use), dev.serial, "use", checked: dev.consent == .approved))
            sub.addItem(decisionItem(L(.ignore), dev.serial, "ignore", checked: dev.consent == .ignored))
            sub.addItem(.separator())
            let f = decisionItem(L(.forget), dev.serial, "forget"); f.isEnabled = dev.consent == .approved || dev.consent == .ignored
            sub.addItem(f)
            it.submenu = sub
            devicesMenu.addItem(it)
        }
    }
}

extension Lang { var description: String { self == .es ? "es" : "en" } }
extension NSFont {
    func withWeight(_ w: NSFont.Weight) -> NSFont { NSFont.systemFont(ofSize: pointSize, weight: w) }
}
