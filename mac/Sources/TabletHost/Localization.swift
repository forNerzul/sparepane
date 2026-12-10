import Foundation

// S4 (Mac): English base + Spanish (es). An in-code table, not Localizable.strings: the app is a SwiftPM executable that
// build-app.sh wraps in a bundle, and a table compiled into the binary works identically from the .app, from `--app` and from
// the self-test, needs no .lproj/CFBundleLocalizations plumbing, and the compiler enforces that every string has both
// languages (the `en`/`es` switches are exhaustive). The language comes from `Locale.preferredLanguages` (first supported
// entry wins, English otherwise); TD_LANG=en|es overrides it for diagnostics.

enum Lang { case en, es }

enum Loc {
    /// First preferred language that is supported ("es", "es-PY", "es-419" → es; "en…" → en); English when none is.
    static func pick(preferred: [String]) -> Lang {
        for p in preferred {
            let code = p.lowercased().split(separator: "-").first.map(String.init) ?? ""
            if code == "es" { return .es }
            if code == "en" { return .en }
        }
        return .en
    }
    static var current: Lang = {
        switch ProcessInfo.processInfo.environment["TD_LANG"] {
        case "es": return .es
        case "en": return .en
        default: return pick(preferred: Locale.preferredLanguages)
        }
    }()
}

enum Str: CaseIterable {
    // host phase
    case stopped, starting, waiting, connectedUsb, connectedWifi, failed
    // USB status line
    case usbAdbMissing, usbNoDevice, usbUnauthorized, usbSettingUp, usbReady, usbProblem, usbConsent, usbIgnoredOnly, usbNoApkHint
    case usbAdbFailed, usbReverseFailed, usbInstallFailed, usbNoApkNotInstalled, usbOpenFailed, noOutput
    // menu
    case start, stop, pairScreen, pairScreenStartFirst, pairedScreens, pairedScreensCount, noPairedScreens, removePairedItem
    case allowWifi, openAtLogin, quit, grantScreenRecording, grantAccessibility, screenLabel, videoStats, pointerStats
    case devices, noDevices, deviceUsing, deviceIgnored, deviceUndecided, deviceConnectedSuffix
    case consentQuestion, use, ignore, forget
    // alerts
    case removeTitle, removeInfo, remove, cancel, thisScreen, removeFailed, loginFailed, loginFailedInfo
    // pairing window
    case pairWindowTitle, pairBody, newCode, qrLabel, macKey, macKeyTip, codeExpired, codeValid, wifiOffNote
    // HiDPI submenu
    case hidpiMenu, hidpiAuto, hidpiOn, hidpiOff
    // host-provided Wi-Fi lines (translated here because they come from Lan/HostRuntime)
    case wifiOff, wifiNoNetwork, wifiStartsWithHost

    /// Strings that are legitimately identical in both languages.
    var sameInBothLanguages: Bool {
        switch self {
        case .failed, .usbProblem, .hidpiMenu, .hidpiAuto: return true   // "Error: %@" / "USB: %@"
        default: return false
        }
    }

    var en: String {
        switch self {
        case .stopped: return "Stopped"
        case .starting: return "Starting…"
        case .waiting: return "Waiting for a screen…"
        case .connectedUsb: return "Connected over USB"
        case .connectedWifi: return "Connected over Wi-Fi"
        case .failed: return "Error: %@"
        case .usbAdbMissing: return "USB: adb not found. Install Android platform-tools (brew install android-platform-tools)"
        case .usbNoDevice: return "USB: no screen (plug it in with USB debugging on)"
        case .usbUnauthorized: return "USB: allow USB debugging on the device"
        case .usbSettingUp: return "USB: setting up the screen…"
        case .usbReady: return "USB: screen ready"
        case .usbProblem: return "USB: %@"
        case .usbConsent: return "USB: waiting for your answer about %@"
        case .usbIgnoredOnly: return "USB: device ignored"
        case .usbNoApkHint: return " (no APK bundled: install the app on the device yourself)"
        case .usbAdbFailed: return "adb failed (%@)"
        case .usbReverseFailed: return "adb reverse failed: %@"
        case .usbInstallFailed: return "App install failed: %@"
        case .usbNoApkNotInstalled: return "the app is not installed on the device and this build has no APK bundled"
        case .usbOpenFailed: return "could not open the app on the device: %@"
        case .noOutput: return "no output"
        case .start: return "Start"
        case .stop: return "Stop"
        case .pairScreen: return "Pair a screen…"
        case .pairScreenStartFirst: return "Pair a screen… (start first)"
        case .pairedScreens: return "Paired screens"
        case .pairedScreensCount: return "Paired screens (%d)"
        case .noPairedScreens: return "No paired screens"
        case .removePairedItem: return "Remove %@ (paired %@)…"
        case .allowWifi: return "Allow Wi-Fi connections"
        case .hidpiMenu: return "HiDPI"
        case .hidpiAuto: return "Auto"
        case .hidpiOn: return "On"
        case .hidpiOff: return "Off"
        case .openAtLogin: return "Open at login"
        case .quit: return "Quit Sparepane"
        case .grantScreenRecording: return "Grant Screen Recording…"
        case .grantAccessibility: return "Grant Accessibility (touch input)…"
        case .screenLabel: return "Screen: %@"
        case .videoStats: return "Video: %.0f fps, %.1f ms host latency"
        case .pointerStats: return "Pointer: %.0f updates/s"
        case .devices: return "Devices"
        case .noDevices: return "No devices yet"
        case .deviceUsing: return "Using it"
        case .deviceIgnored: return "Ignored"
        case .deviceUndecided: return "Not decided"
        case .deviceConnectedSuffix: return "connected"
        case .consentQuestion: return "%@ connected. Use it as a Sparepane screen?"
        case .use: return "Use"
        case .ignore: return "Ignore"
        case .forget: return "Forget"
        case .removeTitle: return "Remove %@?"
        case .removeInfo: return "It will have to be paired again before it can connect."
        case .remove: return "Remove"
        case .cancel: return "Cancel"
        case .thisScreen: return "this screen"
        case .removeFailed: return "Could not remove the screen"
        case .loginFailed: return "Could not change “Open at login”"
        case .loginFailedInfo: return "%@\nThis works from Sparepane.app (best from /Applications)."
        case .pairWindowTitle: return "Pair a screen"
        case .pairBody: return "In the Sparepane app on the device, tap “Pair with a Mac” and scan this code.\nOver USB, a device you approved is paired automatically."
        case .newCode: return "New code"
        case .qrLabel: return "Pairing QR code"
        case .macKey: return "Mac key: %@"
        case .macKeyTip: return "The device shows this fingerprint when it is already paired with another Mac."
        case .codeExpired: return "Code expired"
        case .codeValid: return "Valid for %@, single use"
        case .wifiOffNote: return "Wi-Fi is off: only screens plugged in by USB can pair."
        case .wifiOff: return "Wi-Fi: off"
        case .wifiNoNetwork: return "Wi-Fi: no network"
        case .wifiStartsWithHost: return "Wi-Fi: starts with the host"
        }
    }

    var es: String {
        switch self {
        case .stopped: return "Detenida"
        case .starting: return "Iniciando…"
        case .waiting: return "Esperando una pantalla…"
        case .connectedUsb: return "Conectada por USB"
        case .connectedWifi: return "Conectada por Wi-Fi"
        case .failed: return "Error: %@"
        case .usbAdbMissing: return "USB: no se encontró adb. Instala Android platform-tools (brew install android-platform-tools)"
        case .usbNoDevice: return "USB: sin pantalla (conéctala con la depuración USB activada)"
        case .usbUnauthorized: return "USB: permite la depuración USB en el dispositivo"
        case .usbSettingUp: return "USB: preparando la pantalla…"
        case .usbReady: return "USB: pantalla lista"
        case .usbProblem: return "USB: %@"
        case .usbConsent: return "USB: esperando tu respuesta sobre %@"
        case .usbIgnoredOnly: return "USB: dispositivo ignorado"
        case .usbNoApkHint: return " (esta versión no incluye la APK: instala la app en el dispositivo tú mismo)"
        case .usbAdbFailed: return "falló adb (%@)"
        case .usbReverseFailed: return "falló adb reverse: %@"
        case .usbInstallFailed: return "No se pudo instalar la app: %@"
        case .usbNoApkNotInstalled: return "la app no está instalada en el dispositivo y esta versión no incluye la APK"
        case .usbOpenFailed: return "no se pudo abrir la app en el dispositivo: %@"
        case .noOutput: return "sin salida"
        case .start: return "Iniciar"
        case .stop: return "Detener"
        case .pairScreen: return "Emparejar una pantalla…"
        case .pairScreenStartFirst: return "Emparejar una pantalla… (inicia primero)"
        case .pairedScreens: return "Pantallas emparejadas"
        case .pairedScreensCount: return "Pantallas emparejadas (%d)"
        case .noPairedScreens: return "No hay pantallas emparejadas"
        case .removePairedItem: return "Quitar %@ (emparejada %@)…"
        case .allowWifi: return "Permitir conexiones por Wi-Fi"
        case .hidpiMenu: return "HiDPI"
        case .hidpiAuto: return "Auto"
        case .hidpiOn: return "Sí"
        case .hidpiOff: return "No"
        case .openAtLogin: return "Abrir al iniciar sesión"
        case .quit: return "Salir de Sparepane"
        case .grantScreenRecording: return "Permitir grabación de pantalla…"
        case .grantAccessibility: return "Permitir accesibilidad (entrada táctil)…"
        case .screenLabel: return "Pantalla: %@"
        case .videoStats: return "Video: %.0f fps, %.1f ms de latencia en la Mac"
        case .pointerStats: return "Puntero: %.0f actualizaciones/s"
        case .devices: return "Dispositivos"
        case .noDevices: return "Aún no hay dispositivos"
        case .deviceUsing: return "En uso"
        case .deviceIgnored: return "Ignorado"
        case .deviceUndecided: return "Sin decidir"
        case .deviceConnectedSuffix: return "conectado"
        case .consentQuestion: return "Se conectó %@. ¿Usarlo como pantalla Sparepane?"
        case .use: return "Usar"
        case .ignore: return "Ignorar"
        case .forget: return "Olvidar"
        case .removeTitle: return "¿Quitar %@?"
        case .removeInfo: return "Tendrás que emparejarla de nuevo para que pueda conectarse."
        case .remove: return "Quitar"
        case .cancel: return "Cancelar"
        case .thisScreen: return "esta pantalla"
        case .removeFailed: return "No se pudo quitar la pantalla"
        case .loginFailed: return "No se pudo cambiar «Abrir al iniciar sesión»"
        case .loginFailedInfo: return "%@\nFunciona desde Sparepane.app (mejor desde /Applications)."
        case .pairWindowTitle: return "Emparejar una pantalla"
        case .pairBody: return "En la app Sparepane del dispositivo, toca «Emparejar con una Mac» y escanea este código.\nPor USB, un dispositivo que ya aprobaste se empareja solo."
        case .newCode: return "Código nuevo"
        case .qrLabel: return "Código QR de emparejamiento"
        case .macKey: return "Clave de la Mac: %@"
        case .macKeyTip: return "El dispositivo muestra esta huella cuando ya está emparejado con otra Mac."
        case .codeExpired: return "Código vencido"
        case .codeValid: return "Válido por %@, de un solo uso"
        case .wifiOffNote: return "El Wi-Fi está desactivado: solo se pueden emparejar pantallas conectadas por USB."
        case .wifiOff: return "Wi-Fi: desactivado"
        case .wifiNoNetwork: return "Wi-Fi: sin red"
        case .wifiStartsWithHost: return "Wi-Fi: se activa al iniciar"
        }
    }
}

/// Localized, optionally formatted string (placeholders: %@ for strings, %d, %.0f).
func L(_ s: Str, _ args: CVarArg...) -> String {
    let t = Loc.current == .es ? s.es : s.en
    return args.isEmpty ? t : String(format: t, arguments: args)
}

/// Lan.swift / HostRuntime.swift hand the menu fixed English Wi-Fi lines; known ones are translated, others (addresses) pass through.
func localizedWifiStatus(_ s: String) -> String {
    for k in [Str.wifiOff, .wifiNoNetwork, .wifiStartsWithHost] where s == k.en { return L(k) }
    return s
}
