import Foundation
import CoreGraphics

setvbuf(stdout, nil, _IOLBF, 0)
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
let width = VirtualDisplay.width, height = VirtualDisplay.height

guard let display = VirtualDisplay() else { fail("error: could not create the virtual display") }
print("[host] virtual display created, id=\(display.displayID) \(width)x\(height)@60")

let stats = Stats()
let server = Server(port: port, width: UInt16(width), height: UInt16(height), stats: stats)
let encoder: Encoder
do { encoder = try Encoder(width: width, height: height, stats: stats) } catch { fail("error: encoder: \(error)") }

encoder.onConfig = { server.publish(config: $0) }
encoder.onFrame = { isKey, pts, data in server.publish(frame: data, isKey: isKey, pts: pts) }
server.onKeyframeRequest = { encoder.requestKeyframe() }
// T3: touch -> mouse injection (S4). Only fed by the loopback server; ignored if Accessibility is missing.
let injector = InputInjector(displayID: display.displayID, streamWidth: width, streamHeight: height)
server.onTouch = { injector.handle($0) }
server.onDisconnect = { injector.releaseAll() }

do { try server.start() } catch { fail("error: \(error.localizedDescription)") }
print("[host] listening on 127.0.0.1:\(port)")
stats.start { server.hasClient }

/// Exits after the injector exists: release any held mouse button first (never leave it stuck down).
func failReleasingInput(_ msg: String) -> Never {
    injector.releaseAllSync()
    fail(msg)
}

let capture = Capture(encoder: encoder, stats: stats)
capture.onFailure = { failReleasingInput(String(format: permissionHelp, "\($0)")) }

func shutdownAndExit(_ code: Int32) -> Never {
    injector.releaseAllSync()
    capture.stop(); encoder.stop()
    _ = display   // keep alive until here; process exit removes the virtual display
    exit(code)
}
signal(SIGINT, SIG_IGN); signal(SIGTERM, SIG_IGN)
let sources = [SIGINT, SIGTERM].map { sig -> DispatchSourceSignal in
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
