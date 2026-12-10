import Foundation
import CoreGraphics

setvbuf(stdout, nil, _IOLBF, 0)
signal(SIGPIPE, SIG_IGN)   // a send to a shut-down peer must be a normal EPIPE drop, never kill the host
if ProcessInfo.processInfo.environment["TD_SELFTEST"] != nil { runSelfTest() }
if ProcessInfo.processInfo.environment["TD_GEN_V4_VECTORS"] != nil { print(v4VectorsJSON(), terminator: ""); exit(0) }
if ProcessInfo.processInfo.environment["TD_CRYPTO_HELPER"] != nil { runCryptoHelper() }
// T3/S7: menu bar app mode (Sparepane.app or --app). Never returns; everything below is the CLI host and is unchanged.
if appModeRequested { runMenuBarApp() }

func fail(_ msg: String) -> Never {
    FileHandle.standardError.write(Data((msg + "\n").utf8))
    exit(1)
}

let permissionHelp = """
error: screen capture failed (\"%@\").
Grant Screen Recording permission to the app that launched this binary (Terminal, iTerm, ...):
  System Settings -> Privacy & Security -> Screen & System Audio Recording
then fully quit and relaunch that app and run again.
"""

// TD_PORT overrides the default port 7070 (diagnostics only; still loopback-only).
let port: UInt16 = UInt16(ProcessInfo.processInfo.environment["TD_PORT"] ?? "") ?? 7070
// S5: host identity (Keychain) and the paired-tablet list (Keychain). Both fail closed: if either cannot be read the host does not start.
// TD_KEYCHAIN_SERVICE overrides the Keychain service name (diagnostics/tests only; default dev.sparepane.host).
let keychainService = ProcessInfo.processInfo.environment["TD_KEYCHAIN_SERVICE"] ?? KeychainBlobStore.defaultService
let hostAuth: HostAuth
do {
    // TD_IDENTITY_MEMORY=1 (tests/server_probe.py only): ephemeral identity and paired list, nothing touches the Keychain.
    let inMemory = ProcessInfo.processInfo.environment["TD_IDENTITY_MEMORY"] != nil
    func store(_ account: String) -> BlobStore { inMemory ? MemoryBlobStore() : KeychainBlobStore(service: keychainService, account: account) }
    let identity = try HostIdentity.loadOrCreate(store("identity-p256"))
    let paired = try PairedStore(store("paired-clients"))
    hostAuth = HostAuth(identity: identity, paired: paired, secrets: PairingSecrets())
} catch { fail("error: \(error.localizedDescription)\nThe host identity / paired list live in the login Keychain (service \(keychainService)); allow access or unlock the Keychain and retry.") }
print("[host] identity loaded (\(hostAuth.paired.list.count) paired tablet(s))")
// S2: the display, capture and encoder follow the client's panel size; until a client connects it is the default 1280x800.
let initialPlan = DisplayPlanner.plan(panelWidth: DisplayPlanner.defaultPanel.width, panelHeight: DisplayPlanner.defaultPanel.height)

let stats = Stats()
let server = Server(port: port, width: UInt16(initialPlan.streamWidth), height: UInt16(initialPlan.streamHeight), auth: hostAuth, stats: stats)
// TD_SYNTHETIC=1: test pattern instead of capture; TD_NO_CAPTURE=1: no capture (diagnostics: display + listener without Screen Recording permission).
let sourceKind: StreamPipeline.Source = ProcessInfo.processInfo.environment["TD_SYNTHETIC"] != nil ? .synthetic
    : (ProcessInfo.processInfo.environment["TD_NO_CAPTURE"] != nil ? .none : .capture)
// TD_HIDPI=auto|on|off: HiDPI mode of the virtual display (invalid -> warning and auto).
let hidpiEnv = HiDPIMode.fromEnv(ProcessInfo.processInfo.environment["TD_HIDPI"])
if let w = hidpiEnv.warning { print("[host] \(w)") }
let pipeline = StreamPipeline(server: server, stats: stats, source: sourceKind, hidpiMode: hidpiEnv.mode ?? .auto)
pipeline.install()
// T3: touch -> mouse injection (S4). Only fed by the loopback server; ignored if Accessibility is missing.
server.onDisconnect = { pipeline.releaseInput() }
do { try pipeline.configure(plan: initialPlan) } catch { fail("error: \(error.localizedDescription)") }
print("[host] virtual display created, id=\(pipeline.displayID ?? 0) \(initialPlan.logicalWidth)x\(initialPlan.logicalHeight)@60")

do { try server.start() } catch { fail("error: \(error.localizedDescription)") }
print("[host] listening on 127.0.0.1:\(port)")
// T4/S6: Wi-Fi is opt-in for the CLI host (TD_WIFI=1): LAN listeners + Bonjour, same as the menu bar app's "Allow Wi-Fi connections".
let wifiRequested = ProcessInfo.processInfo.environment["TD_WIFI"] == "1"
let wifiController = WifiController(server: server, auth: hostAuth, enabled: wifiRequested)
if wifiRequested { wifiController.start(); print("[host] \(wifiController.statusText)") }
// S4: TD_PAIR=1 issues a single-use pairing secret (5 minutes) and emits the pairing URI. With TD_PAIR_FILE=<path> the URI goes to
// that file (mode 0600) only, so run.sh can hand it to the tablet without it appearing in the terminal log; otherwise it is
// printed on stdout (this is the one place the secret is ever printed). h/p: the best LAN IPv4 with TD_WIFI=1, else the USB loopback endpoint.
if ProcessInfo.processInfo.environment["TD_PAIR"] != nil {
    let uri = PairingURI.make(host: Lan.pairingHost(wifiEnabled: wifiRequested), port: port, name: Host.current().localizedName ?? "Mac",
                              hostKey: hostAuth.identity.publicKey, secret: hostAuth.secrets.issue())
    if let path = ProcessInfo.processInfo.environment["TD_PAIR_FILE"], !path.isEmpty {
        let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0o600)
        guard fd >= 0, write(fd, uri + "\n", uri.utf8.count + 1) == uri.utf8.count + 1 else { fail("error: cannot write the pairing URI to TD_PAIR_FILE") }
        fchmod(fd, 0o600); close(fd)
        print("[pair] pairing URI written to TD_PAIR_FILE (valid for 5 minutes, single use)")
    } else {
        print("[pair] \(uri)")
        print("[pair] valid for 5 minutes, single use")
    }
    if let png = ProcessInfo.processInfo.environment["TD_QR_PNG"], !png.isEmpty {
        guard writeQRPNG(uri, path: png) else { fail("error: cannot write the pairing QR to TD_QR_PNG") }
        print("[pair] pairing QR written to TD_QR_PNG")
    }
}
stats.start { server.hasClient }
// T9/S10: the pointer is drawn by the tablet, from position/image packets (the tracker lives in the pipeline).
server.onConnect = { pipeline.wakeCursor() }   // S11b: the pointer is only polled while a client is connected
if server.hasClient { pipeline.wakeCursor() }   // a client that connected before the callback was set

/// Exits after the injector exists: release any held mouse button first (never leave it stuck down).
func failReleasingInput(_ msg: String) -> Never {
    pipeline.releaseInputSync()
    fail(msg)
}

pipeline.onCaptureFailure = { err, _ in failReleasingInput(String(format: permissionHelp, "\(err.localizedDescription)")) }

func shutdownAndExit(_ code: Int32) -> Never {
    pipeline.stop(); wifiController.stop()   // process exit removes the virtual display
    exit(code)
}
signal(SIGINT, SIG_IGN); signal(SIGTERM, SIG_IGN); signal(SIGHUP, SIG_IGN)   // SIGHUP: terminal window closed
let sources = [SIGINT, SIGTERM, SIGHUP].map { sig -> DispatchSourceSignal in
    let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    s.setEventHandler { print("[host] shutting down"); shutdownAndExit(0) }
    s.resume(); return s
}

// Diagnostics: SIGUSR1 flips "Allow Wi-Fi connections" on the running CLI host (the menu bar app has a toggle for this).
signal(SIGUSR1, SIG_IGN)
var wifiOn = wifiRequested
let wifiToggleSource: DispatchSourceSignal = {
    let s = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
    s.setEventHandler { wifiOn.toggle(); wifiController.start(); wifiController.setEnabled(wifiOn); print("[host] \(wifiController.statusText)") }
    s.resume(); return s
}()

dispatchMain()
