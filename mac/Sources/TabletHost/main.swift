import Foundation
import CoreGraphics

setvbuf(stdout, nil, _IOLBF, 0)
signal(SIGPIPE, SIG_IGN)   // a send to a shut-down peer must be a normal EPIPE drop, never kill the host
if ProcessInfo.processInfo.environment["TD_SELFTEST"] != nil { runSelfTest() }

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
// S3: the session token comes from TD_TOKEN (run.sh generates it); the host refuses to start without it.
let tokenBytes = Array((ProcessInfo.processInfo.environment["TD_TOKEN"] ?? "").utf8)
if tokenBytes.isEmpty || tokenBytes.count > Proto.maxTokenLength {
    fail("error: TD_TOKEN is missing, empty or longer than \(Proto.maxTokenLength) bytes.\nStart the host through ./run.sh (it generates a session token), or export TD_TOKEN=<random secret, e.g. $(openssl rand -hex 16)> and pass the same value to the app with: adb shell am start -n dev.tablet.display/.MainActivity --es token <secret>")
}
let width = VirtualDisplay.width, height = VirtualDisplay.height

guard let display = VirtualDisplay() else { fail("error: could not create the virtual display") }
print("[host] virtual display created, id=\(display.displayID) \(width)x\(height)@60")

let stats = Stats()
let server = Server(port: port, width: UInt16(width), height: UInt16(height), token: tokenBytes, stats: stats)
let encoder: Encoder
do { encoder = try Encoder(width: width, height: height, stats: stats) } catch { fail("error: encoder: \(error)") }

encoder.onConfig = { server.publish(config: $0) }
encoder.onFrame = { isKey, isRepeat, pts, data in server.publish(frame: data, isKey: isKey, isRepeat: isRepeat, pts: pts) }
server.onKeyframeRequest = { encoder.requestKeyframe() }
// T3: touch -> mouse injection (S4). Only fed by the loopback server; ignored if Accessibility is missing.
let injector = InputInjector(displayID: display.displayID, streamWidth: width, streamHeight: height)
server.onTouch = { injector.handle($0) }
server.onDisconnect = { injector.releaseAll() }

do { try server.start() } catch { fail("error: \(error.localizedDescription)") }
print("[host] listening on 127.0.0.1:\(port)")
stats.start { server.hasClient }
// T9/S10: the pointer is drawn by the tablet, from position/image packets.
let cursorTracker = CursorTracker(displayID: display.displayID, streamWidth: width, streamHeight: height, server: server)
cursorTracker.prime()
server.onConnect = { cursorTracker.wake() }   // S11b: the pointer is only polled while a client is connected
if server.hasClient { cursorTracker.wake() }   // a client that connected before the callback was set

/// Exits after the injector exists: release any held mouse button first (never leave it stuck down).
func failReleasingInput(_ msg: String) -> Never {
    injector.releaseAllSync()
    fail(msg)
}

let capture = Capture(encoder: encoder, stats: stats)
capture.onFailure = { failReleasingInput(String(format: permissionHelp, "\($0)")) }

func shutdownAndExit(_ code: Int32) -> Never {
    injector.releaseAllSync()
    cursorTracker.stop(); capture.stop(); encoder.stop()
    _ = display   // keep alive until here; process exit removes the virtual display
    exit(code)
}
signal(SIGINT, SIG_IGN); signal(SIGTERM, SIG_IGN); signal(SIGHUP, SIG_IGN)   // SIGHUP: terminal window closed
let sources = [SIGINT, SIGTERM, SIGHUP].map { sig -> DispatchSourceSignal in
    let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    s.setEventHandler { print("[host] shutting down"); shutdownAndExit(0) }
    s.resume(); return s
}

let synthetic = SyntheticSource()
if ProcessInfo.processInfo.environment["TD_SYNTHETIC"] != nil {
    synthetic.start(encoder: encoder, stats: stats, width: width, height: height)   // diagnostics only
}
// TD_NO_CAPTURE=1 skips capture (diagnostics: verify display + listener without Screen Recording permission).
if ProcessInfo.processInfo.environment["TD_NO_CAPTURE"] == nil && ProcessInfo.processInfo.environment["TD_SYNTHETIC"] == nil { Task {
    do { try await capture.start(displayID: display.displayID, width: width, height: height); print("[host] capture started") }
    catch { failReleasingInput(String(format: permissionHelp, "\(error.localizedDescription)")) }
} }
dispatchMain()
