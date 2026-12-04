import Foundation
import CoreGraphics

/// The host lifecycle (virtual display, capture, encoder, loopback server, input, pointer) as an object the menu bar app can
/// start and stop. Mirrors what main.swift does for the CLI host; the CLI path is unchanged. Not used by main.swift.
/// All methods run on the main thread; callbacks are delivered on the main thread.
final class HostRuntime {
    let port: UInt16
    let auth: HostAuth
    /// Connection state changed (re-read `connected`, `connectedLabel`).
    var onChange: (() -> Void)?
    var onStats: ((StatsSnapshot) -> Void)?
    /// Fatal runtime failure (e.g. Screen Recording missing): the runtime has already stopped itself.
    var onFailure: ((String) -> Void)?

    private(set) var isRunning = false
    private var display: VirtualDisplay?
    private var stats: Stats?
    private var server: Server?
    private var encoder: Encoder?
    private var injector: InputInjector?
    private var cursorTracker: CursorTracker?
    private var capture: Capture?
    private var synthetic: SyntheticSource?
    private var wifi: WifiController?
    private var generation = 0
    /// "Allow Wi-Fi connections" (persisted by the app). Changing it takes effect immediately while the host runs.
    private(set) var wifiEnabled: Bool

    init(port: UInt16, auth: HostAuth, wifiEnabled: Bool = true) { self.port = port; self.auth = auth; self.wifiEnabled = wifiEnabled }

    func setWifiEnabled(_ on: Bool) {
        wifiEnabled = on
        wifi?.setEnabled(on)
        onChange?()
    }

    var wifiStatusText: String { wifi?.statusText ?? (wifiEnabled ? "Wi-Fi: starts with the host" : "Wi-Fi: off") }
    /// LAN IPv4 for the pairing link (127.0.0.1 when Wi-Fi is off or there is no LAN).
    var pairingHost: String { Lan.pairingHost(wifiEnabled: wifiEnabled) }

    var connected: Bool { server?.hasClient ?? false }
    var transport: Transport { server?.currentTransport ?? .usb }
    /// Label stored when the tablet was paired ("Tablet 1280x800"); nil when not connected.
    var connectedLabel: String? {
        guard let key = server?.currentClientKey else { return nil }
        for c in auth.paired.list {
            if let k = base64urlDecode(c.key), ctEqual(k, key) { return c.label }
        }
        return "Tablet"
    }

    /// Diagnostics env, same as the CLI host: TD_NO_CAPTURE=1 (no capture), TD_SYNTHETIC=1 (test pattern instead of capture).
    func start() throws {
        guard !isRunning else { return }
        let env = ProcessInfo.processInfo.environment
        let width = VirtualDisplay.width, height = VirtualDisplay.height
        guard let display = VirtualDisplay() else { throw RuntimeError("could not create the virtual display") }
        let stats = Stats()
        stats.printReports = false
        let server = Server(port: port, width: UInt16(width), height: UInt16(height), auth: auth, stats: stats)
        let encoder: Encoder
        do { encoder = try Encoder(width: width, height: height, stats: stats) } catch { throw RuntimeError("encoder: \(error)") }
        encoder.onConfig = { server.publish(config: $0) }
        encoder.onFrame = { isKey, isRepeat, pts, data in server.publish(frame: data, isKey: isKey, isRepeat: isRepeat, pts: pts) }
        server.onKeyframeRequest = { encoder.requestKeyframe() }
        let injector = InputInjector(displayID: display.displayID, streamWidth: width, streamHeight: height)
        server.onTouch = { injector.handle($0) }
        do { try server.start() } catch { encoder.stop(); throw RuntimeError(error.localizedDescription) }   // display is released with this scope
        let wifi = WifiController(server: server, auth: auth, enabled: wifiEnabled)
        wifi.onChange = { [weak self] in self?.onChange?() }
        wifi.start()
        self.wifi = wifi
        let cursor = CursorTracker(displayID: display.displayID, streamWidth: width, streamHeight: height, server: server)
        cursor.prime()
        server.onConnect = { [weak self] in cursor.wake(); DispatchQueue.main.async { self?.onChange?() } }
        server.onDisconnect = { [weak self] in injector.releaseAll(); DispatchQueue.main.async { self?.onChange?() } }
        stats.onReport = { [weak self] snap in DispatchQueue.main.async { self?.onStats?(snap) } }
        stats.start { server.hasClient }
        self.display = display; self.stats = stats; self.server = server; self.encoder = encoder
        self.injector = injector; self.cursorTracker = cursor
        isRunning = true
        generation += 1
        let gen = generation
        print("[app] host started on 127.0.0.1:\(port) (\(wifiStatusText)), display \(display.displayID) bounds \(CGDisplayBounds(display.displayID))")

        if env["TD_SYNTHETIC"] != nil {
            let s = SyntheticSource(); s.start(encoder: encoder, stats: stats, width: width, height: height); synthetic = s
        } else if env["TD_NO_CAPTURE"] == nil {
            let capture = Capture(encoder: encoder, stats: stats)
            self.capture = capture
            capture.onFailure = { [weak self] err in
                DispatchQueue.main.async { self?.fail("screen capture stopped: \(err.localizedDescription)", gen) }
            }
            let id = display.displayID
            Task { @MainActor [weak self] in
                do { try await capture.start(displayID: id, width: width, height: height) } catch {
                    if self?.generation == gen { self?.fail("Screen Recording is not allowed or capture failed (\(error.localizedDescription))", gen) }
                    else { capture.stop() }
                    return
                }
                if self?.generation != gen { capture.stop() } else { print("[app] capture started") }   // stopped while capture was starting
            }
        }
    }

    private func fail(_ message: String, _ gen: Int) {
        guard gen == generation, isRunning else { return }
        stop()
        onFailure?(message)
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        generation += 1
        injector?.releaseAllSync()   // never leave the mouse button down
        cursorTracker?.stop()
        capture?.onFailure = nil
        capture?.stop()
        synthetic?.stop()
        encoder?.stop()
        wifi?.stop()
        server?.stop()
        stats?.stop()
        display = nil; stats = nil; server = nil; wifi = nil; encoder = nil; injector = nil; cursorTracker = nil; capture = nil; synthetic = nil
        print("[app] host stopped")
        onChange?()
    }
}

struct RuntimeError: LocalizedError {
    let message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}
