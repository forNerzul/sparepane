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
    private var stats: Stats?
    private var server: Server?
    private var pipeline: StreamPipeline?   // display, capture, encoder, input and pointer, rebuilt per client panel size (S2)
    private var wifi: WifiController?
    private var generation = 0
    /// "Allow Wi-Fi connections" (persisted by the app). Changing it takes effect immediately while the host runs.
    private(set) var wifiEnabled: Bool

    /// HiDPI mode for the virtual display (persisted by the app). Changing it while a tablet is connected reconnects it (S3).
    private(set) var hidpiMode: HiDPIMode

    init(port: UInt16, auth: HostAuth, wifiEnabled: Bool = true, hidpiMode: HiDPIMode = .auto) {
        self.port = port; self.auth = auth; self.wifiEnabled = wifiEnabled; self.hidpiMode = hidpiMode
    }

    func setHiDPIMode(_ mode: HiDPIMode) {
        hidpiMode = mode
        pipeline?.setHiDPIMode(mode)   // pipeline queue: rebuilds and drops the client only if its plan changes
        onChange?()
    }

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
        let plan = DisplayPlanner.plan(panelWidth: DisplayPlanner.defaultPanel.width, panelHeight: DisplayPlanner.defaultPanel.height)
        let stats = Stats()
        stats.printReports = false
        let server = Server(port: port, width: UInt16(plan.streamWidth), height: UInt16(plan.streamHeight), auth: auth, stats: stats)
        let source: StreamPipeline.Source = env["TD_SYNTHETIC"] != nil ? .synthetic : (env["TD_NO_CAPTURE"] != nil ? .none : .capture)
        let pipeline = StreamPipeline(server: server, stats: stats, source: source, hidpiMode: hidpiMode)
        pipeline.install()
        generation += 1
        let gen = generation
        pipeline.onCaptureFailure = { [weak self] err, started in
            guard let self, self.generation == gen else { return }
            self.fail(started ? "Screen Recording is not allowed or capture failed (\(err.localizedDescription))" : "screen capture stopped: \(err.localizedDescription)", gen)
        }
        do { try pipeline.configure(plan: plan) } catch { pipeline.stop(); throw error }
        do { try server.start() } catch { pipeline.stop(); throw RuntimeError(error.localizedDescription) }
        let wifi = WifiController(server: server, auth: auth, enabled: wifiEnabled)
        wifi.onChange = { [weak self] in self?.onChange?() }
        wifi.start()
        self.wifi = wifi
        server.onConnect = { [weak self] in pipeline.wakeCursor(); DispatchQueue.main.async { self?.onChange?() } }
        server.onDisconnect = { [weak self] in pipeline.releaseInput(); DispatchQueue.main.async { self?.onChange?() } }
        stats.onReport = { [weak self] snap in DispatchQueue.main.async { self?.onStats?(snap) } }
        stats.start { server.hasClient }
        self.stats = stats; self.server = server; self.pipeline = pipeline
        isRunning = true
        print("[app] host started on 127.0.0.1:\(port) (\(wifiStatusText)), display \(pipeline.displayID ?? 0) bounds \(CGDisplayBounds(pipeline.displayID ?? 0))")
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
        server?.clearClientPanel()
        pipeline?.stop()   // releases any held mouse button, stops pointer/capture/encoder, drops the display
        wifi?.stop()
        server?.stop()
        stats?.stop()
        stats = nil; server = nil; wifi = nil; pipeline = nil
        print("[app] host stopped")
        onChange?()
    }
}

struct RuntimeError: LocalizedError {
    let message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}
