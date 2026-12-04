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
    private var snapshot: StatsSnapshot?
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private var refreshTimer: Timer?
    private var pairingWindow: PairingWindowController?
    private var signalSources: [DispatchSourceSignal] = []

    // Menu items updated in place while the menu is open.
    private let stateItem = NSMenuItem(), tabletItem = NSMenuItem(), usbItem = NSMenuItem(), wifiItem = NSMenuItem(), wifiToggleItem = NSMenuItem()
    private let videoItem = NSMenuItem(), pointerItem = NSMenuItem()
    private let toggleItem = NSMenuItem(), pairItem = NSMenuItem(), pairedItem = NSMenuItem()
    private let screenItem = NSMenuItem(), axItem = NSMenuItem(), loginItem = NSMenuItem(), quitItem = NSMenuItem()
    private let pairedMenu = NSMenu()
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
            let rt = HostRuntime(port: port, auth: a, wifiEnabled: wifiPreference)
            rt.onChange = { [weak self] in self?.refresh() }
            rt.onStats = { [weak self] s in self?.snapshot = s; self?.refreshStats() }
            rt.onFailure = { [weak self] m in self?.hostFailed(m) }
            runtime = rt
            if env["TD_APP_NO_ADB"] == nil {
                let u = UsbAutomation(port: port)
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

    @objc private func toggleHost() {
        loadAuth()
        guard let runtime else { failure = authError; refresh(); return }
        if runtime.isRunning {
            usb?.stop()
            runtime.stop()
            pairingWindow?.close()
            snapshot = nil
        } else {
            failure = nil
            do {
                try runtime.start()
                usb?.start()
            } catch { failure = error.localizedDescription }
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
                                                    wifiNote: { [weak self] in (self?.runtime?.wifiEnabled ?? true) ? "" : "Wi-Fi is off: only tablets plugged in by USB can pair." }) { [weak self] in self?.makePairingURI() ?? "" }
        }
        pairingWindow?.show()
    }

    @objc private func removePaired(_ sender: NSMenuItem) {
        guard let auth, let key = sender.representedObject as? String, let raw = base64urlDecode(key) else { return }
        let label = auth.paired.list.first { $0.key == key }?.label ?? "this tablet"
        let alert = NSAlert()
        alert.messageText = "Remove \(label)?"
        alert.informativeText = "It will have to be paired again before it can connect."
        alert.addButton(withTitle: "Remove"); alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do { try auth.paired.remove(key: raw) } catch {
            let e = NSAlert(); e.messageText = "Could not remove the tablet"; e.informativeText = error.localizedDescription; e.runModal()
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
            a.messageText = "Could not change Open at login"
            a.informativeText = "\(error.localizedDescription)\nThis works from Sparepane.app (best from /Applications)."
            NSApp.activate(ignoringOtherApps: true); a.runModal()
        }
        refresh()
    }

    @objc private func quit() { NSApp.terminate(nil) }

    // MARK: menu

    private func buildMenu() {
        for i in [stateItem, tabletItem, usbItem, wifiItem, videoItem, pointerItem] { i.isEnabled = false }
        wifiToggleItem.title = "Allow Wi-Fi connections"; wifiToggleItem.action = #selector(toggleWifi); wifiToggleItem.target = self
        toggleItem.action = #selector(toggleHost); toggleItem.target = self
        pairItem.title = "Pair a tablet…"; pairItem.action = #selector(showPairing); pairItem.target = self
        pairedItem.title = "Paired tablets"; pairedItem.submenu = pairedMenu
        screenItem.title = "Grant Screen Recording…"; screenItem.action = #selector(openScreenRecording); screenItem.target = self
        axItem.title = "Grant Accessibility (touch input)…"; axItem.action = #selector(openAccessibility); axItem.target = self
        loginItem.title = "Open at login"; loginItem.action = #selector(toggleLogin); loginItem.target = self
        quitItem.title = "Quit Sparepane"; quitItem.action = #selector(quit); quitItem.target = self; quitItem.keyEquivalent = "q"
        menu.delegate = self
        menu.autoenablesItems = false
        for i in [stateItem, tabletItem, usbItem, wifiItem, videoItem, pointerItem, .separator(), toggleItem, pairItem, wifiToggleItem, pairedItem,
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
            videoItem.title = String(format: "Video: %.0f fps, %.1f ms host latency", s.sentFps, s.videoLatencyMs)
            pointerItem.title = String(format: "Pointer: %.0f updates/s", s.cursorPerSec)
            videoItem.isHidden = false; pointerItem.isHidden = false
        } else { videoItem.isHidden = true; pointerItem.isHidden = true }
    }

    /// Updates every item from the current state (cheap; also called once a second while the menu is open).
    func refresh() {
        let p = phase
        let running = runtime?.isRunning ?? false
        stateItem.title = p.title
        if let button = statusItem?.button {
            let name: String
            switch p {
            case .connected: name = "ipad.landscape.badge.play"
            case .waiting, .starting: name = "ipad.landscape"
            default: name = "ipad.landscape"
            }
            let img = NSImage(systemSymbolName: name, accessibilityDescription: "Sparepane: \(p.title)")
                ?? NSImage(systemSymbolName: "display", accessibilityDescription: "Sparepane")
            img?.isTemplate = true
            button.image = img
            button.appearsDisabled = !running
            button.toolTip = "Sparepane: \(p.title)"
        }
        if let label = runtime?.connectedLabel, case .connected = p {
            tabletItem.title = "Tablet: \(label)"; tabletItem.isHidden = false
        } else { tabletItem.isHidden = true }
        let u = running ? usbStatus.text : ""
        usbItem.title = u; usbItem.isHidden = u.isEmpty
        if running, let usb, !usb.hasBundledApk, usbStatus == .noDevice { usbItem.title = u + " (no APK bundled: install the tablet app yourself)" }
        wifiItem.title = runtime?.wifiStatusText ?? ""; wifiItem.isHidden = !running
        wifiToggleItem.state = (runtime?.wifiEnabled ?? wifiPreference) ? .on : .off
        refreshStats()
        toggleItem.title = running ? "Stop" : "Start"
        toggleItem.isEnabled = true
        pairItem.isEnabled = running
        pairItem.title = running ? "Pair a tablet…" : "Pair a tablet… (start first)"
        rebuildPaired()

        // Permissions: only what is missing, each with a button to the right System Settings pane.
        let screenOK = CGPreflightScreenCaptureAccess(), axOK = AXIsProcessTrusted()
        screenItem.isHidden = screenOK; axItem.isHidden = axOK; sepPermissions.isHidden = screenOK && axOK
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
        if env["TD_APP_DUMP_MENU"] != nil { dumpMenu() }
    }

    /// Diagnostics (TD_APP_DUMP_MENU=1): prints the visible menu whenever it changes, so states can be checked without clicking.
    private var lastDump = ""
    private func dumpMenu() {
        let lines = menu.items.filter { !$0.isHidden }.map { i -> String in
            i.isSeparatorItem ? "  ----" : "  [\(i.isEnabled ? (i.state == .on ? "x" : " ") : "-")] \(i.title)" + (i.submenu.map { " >" + $0.items.map(\.title).joined(separator: " | ") } ?? "")
        }
        let d = lines.joined(separator: "\n")
        if d != lastDump { lastDump = d; print("[menu] icon: \(statusItem?.button?.toolTip ?? "-")\n\(d)") }
    }

    private func rebuildPaired() {
        let list = auth?.paired.list ?? []
        let key = list.map(\.key).joined(separator: ",")
        if pairedMenu.items.map({ ($0.representedObject as? String) ?? "" }).joined(separator: ",") == key && !list.isEmpty { return }
        pairedMenu.removeAllItems()
        if list.isEmpty {
            let none = NSMenuItem(title: "No paired tablets", action: nil, keyEquivalent: ""); none.isEnabled = false
            pairedMenu.addItem(none)
        }
        for c in list {
            let it = NSMenuItem(title: "Remove \(c.label) (paired \(c.paired.prefix(10)))…", action: #selector(removePaired(_:)), keyEquivalent: "")
            it.target = self; it.representedObject = c.key
            pairedMenu.addItem(it)
        }
        pairedItem.title = list.isEmpty ? "Paired tablets" : "Paired tablets (\(list.count))"
    }
}
