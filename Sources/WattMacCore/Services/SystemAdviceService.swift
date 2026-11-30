import AppKit
import CoreGraphics
import CoreWLAN
import Darwin
import Foundation
import IOBluetooth

/// Inspects live macOS hardware state (display brightness, Bluetooth, Wi-Fi, Low Power Mode, Dark Mode)
/// and builds contextual, 1-click power-saving recommendations.
public final class SystemAdviceService: @unchecked Sendable {
    private struct HardwareRestoreSnapshot {
        var brightness: Float?
        var disabledBluetoothByWattMac: Bool = false
        var disabledWifiByWattMac: Bool = false
        var enabledDarkModeByWattMac: Bool = false
    }

    private let lock = NSLock()
    private var previousBrightness: Float?
    private var presetSnapshot = HardwareRestoreSnapshot()

    public init() {}

    // MARK: - Live State Inspection (Zero sudo)

    public func readSystemState() -> SystemPowerState {
        let brightness = readDisplayBrightness().map { Double($0) }
        let btState = readBluetoothState()
        let wifiState = readWiFiState()
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        let darkMode = readDarkModeEnabled()

        return SystemPowerState(
            displayBrightness: brightness,
            bluetoothPowered: btState.powered,
            bluetoothConnectedDevices: btState.connectedNames,
            wifiPowered: wifiState.powered,
            wifiConnected: wifiState.connected,
            lowPowerModeEnabled: lowPower,
            darkModeEnabled: darkMode
        )
    }

    // MARK: - Pure Advice Builder (100% Unit-Testable)

    public static func buildAdvice(
        state: SystemPowerState,
        battery: BatterySnapshot,
        items: [AppEnergyItem],
        hasSavedPreviousBrightness: Bool = false,
        learnedParams: LearnedPowerParameters = .physicalDefaults,
        usbPower: USBPowerSnapshot = .empty
    ) -> [PowerAdviceItem] {
        var advice: [PowerAdviceItem] = []

        // 0. Connected external USB / USB-C peripherals draining battery (e.g. charging iPhone, SSD, hub)
        for device in usbPower.devices {
            let scaledWatts = learnedParams.sampleCount >= 20
                ? learnedParams.estimatedUSBWatts(allocatedWatts: device.allocatedMaxWatts)
                : device.estimatedWatts
            let cappedWatts = battery.systemWatts > 1.0
                ? min(scaledWatts, max(0.2, battery.systemWatts - 2.0))
                : scaledWatts
            let gainStr: String
            if let mins = battery.estimatedGainMinutes(savingWatts: cappedWatts) {
                gainStr = " · débrancher : \(BatterySnapshot.formatGain(minutes: mins))"
            } else {
                gainStr = ""
            }
            let isRecommended = battery.isOnBattery && cappedWatts >= 0.8
            advice.append(
                PowerAdviceItem(
                    id: "advice.usb.\(device.id)",
                    kind: .usbPeripheral,
                    title: "\(device.name) branché en USB-C",
                    subtitle: "\(device.formattedAllocated)\(battery.isOnBattery ? gainStr : " · alimenté via secteur")",
                    symbolName: device.category.symbolName,
                    actionLabel: "Débrancher",
                    undoLabel: nil,
                    estimatedWattsSaved: cappedWatts,
                    status: isRecommended ? .recommended : .optional,
                    isSafeForBatchApply: false
                )
            )
        }

        // 1. Display Brightness (uses this Mac's learned brightness^2 curve!)
        if let brightness = state.displayBrightness {
            let pct = Int((brightness * 100.0).rounded())
            if pct >= 62 {
                let estWatts = learnedParams.estimatedBrightnessSavings(from: brightness, to: 0.50)
                advice.append(
                    PowerAdviceItem(
                        id: "advice.brightness",
                        kind: .displayBrightness,
                        title: "Baisser la luminosité (\(pct)%)",
                        subtitle: "L’écran est souvent le 1er poste de conso · passer à 50%",
                        symbolName: "sun.max.fill",
                        actionLabel: "Mettre à 50%",
                        undoLabel: nil,
                        estimatedWattsSaved: estWatts,
                        status: .recommended,
                        isSafeForBatchApply: true
                    )
                )
            } else {
                advice.append(
                    PowerAdviceItem(
                        id: "advice.brightness",
                        kind: .displayBrightness,
                        title: "Luminosité maîtrisée (\(pct)%)",
                        subtitle: "Bon équilibre visibilité / autonomie",
                        symbolName: "sun.min.fill",
                        actionLabel: "Mettre à 50%",
                        undoLabel: hasSavedPreviousBrightness ? "Restaurer" : nil,
                        estimatedWattsSaved: 0,
                        status: .optimized,
                        isSafeForBatchApply: false
                    )
                )
            }
        }

        // 2. macOS Low Power Mode
        if !state.lowPowerModeEnabled {
            let estWatts = battery.systemWatts >= 10 ? min(battery.systemWatts * 0.18, 2.5) : 1.0
            advice.append(
                PowerAdviceItem(
                    id: "advice.lowpower",
                    kind: .lowPowerMode,
                    title: "Activer le mode Économie d’énergie",
                    subtitle: "Réduit la fréquence CPU, le rafraîchissement écran et les tâches de fond",
                    symbolName: "battery.100percent.bolt",
                    actionLabel: "Activer",
                    undoLabel: nil,
                    estimatedWattsSaved: estWatts,
                    status: battery.isOnBattery ? .recommended : .optional,
                    isSafeForBatchApply: false // Uses native macOS Touch ID / admin confirmation
                )
            )
        } else {
            advice.append(
                PowerAdviceItem(
                    id: "advice.lowpower",
                    kind: .lowPowerMode,
                    title: "Mode Économie d’énergie actif",
                    subtitle: "macOS limite déjà la consommation énergétique",
                    symbolName: "battery.100percent.bolt",
                    actionLabel: "Activer",
                    undoLabel: "Désactiver",
                    estimatedWattsSaved: 0,
                    status: .optimized,
                    isSafeForBatchApply: false
                )
            )
        }

        // 3. Bluetooth (smart: urgent when ON with 0 devices connected; gentle optional when devices connected)
        if let btOn = state.bluetoothPowered {
            if btOn {
                if state.bluetoothConnectedDevices.isEmpty {
                    advice.append(
                        PowerAdviceItem(
                            id: "advice.bluetooth",
                            kind: .bluetooth,
                            title: "Couper le Bluetooth",
                            subtitle: "Activé sans aucun appareil connecté",
                            symbolName: "wave.3.right",
                            actionLabel: "Couper",
                            undoLabel: nil,
                            estimatedWattsSaved: learnedParams.wBluetooth,
                            status: .recommended,
                            isSafeForBatchApply: true
                        )
                    )
                } else {
                    let names = state.bluetoothConnectedDevices.prefix(2).joined(separator: ", ")
                    let suffix = state.bluetoothConnectedDevices.count > 2 ? "…" : ""
                    advice.append(
                        PowerAdviceItem(
                            id: "advice.bluetooth",
                            kind: .bluetooth,
                            title: "Bluetooth actif (\(state.bluetoothConnectedDevices.count) connecté\(state.bluetoothConnectedDevices.count > 1 ? "s" : ""))",
                            subtitle: "\(names)\(suffix) · couper déconnectera ces appareils",
                            symbolName: "wave.3.right",
                            actionLabel: "Couper",
                            undoLabel: nil,
                            estimatedWattsSaved: learnedParams.wBluetooth,
                            status: .optional,
                            isSafeForBatchApply: false
                        )
                    )
                }
            } else {
                advice.append(
                    PowerAdviceItem(
                        id: "advice.bluetooth",
                        kind: .bluetooth,
                        title: "Bluetooth coupé",
                        subtitle: "Aucune consommation radio Bluetooth",
                        symbolName: "wave.3.right",
                        actionLabel: "Couper",
                        undoLabel: "Réactiver",
                        estimatedWattsSaved: 0,
                        status: .optimized,
                        isSafeForBatchApply: false
                    )
                )
            }
        }

        // 4. Wi-Fi (recommended ONLY if ON with no active network, e.g. train/plane; optional if connected)
        if let wifiOn = state.wifiPowered {
            if wifiOn && !state.wifiConnected {
                advice.append(
                    PowerAdviceItem(
                        id: "advice.wifi",
                        kind: .wifi,
                        title: "Couper le Wi-Fi (non connecté)",
                        subtitle: "La puce scanne les réseaux en continu sans connexion",
                        symbolName: "wifi.slash",
                        actionLabel: "Couper",
                        undoLabel: nil,
                        estimatedWattsSaved: learnedParams.wWifi,
                        status: .recommended,
                        isSafeForBatchApply: true
                    )
                )
            } else if wifiOn {
                advice.append(
                    PowerAdviceItem(
                        id: "advice.wifi",
                        kind: .wifi,
                        title: "Wi-Fi actif (connecté)",
                        subtitle: "Couper uniquement si tu travailles hors-ligne",
                        symbolName: "wifi",
                        actionLabel: "Couper",
                        undoLabel: nil,
                        estimatedWattsSaved: learnedParams.wWifi,
                        status: .optional,
                        isSafeForBatchApply: false
                    )
                )
            } else {
                advice.append(
                    PowerAdviceItem(
                        id: "advice.wifi",
                        kind: .wifi,
                        title: "Wi-Fi coupé",
                        subtitle: "Mode hors-ligne actif",
                        symbolName: "wifi.slash",
                        actionLabel: "Couper",
                        undoLabel: "Réactiver",
                        estimatedWattsSaved: 0,
                        status: .optimized,
                        isSafeForBatchApply: false
                    )
                )
            }
        }

        // 5. Dark Mode
        if !state.darkModeEnabled {
            advice.append(
                PowerAdviceItem(
                    id: "advice.darkmode",
                    kind: .darkMode,
                    title: "Passer en mode Sombre",
                    subtitle: "Réduit la puissance du rétroéclairage Mini-LED / écrans sombres",
                    symbolName: "moon.fill",
                    actionLabel: "Activer",
                    undoLabel: nil,
                    estimatedWattsSaved: 0.3,
                    status: .recommended,
                    isSafeForBatchApply: true
                )
            )
        } else {
            advice.append(
                PowerAdviceItem(
                    id: "advice.darkmode",
                    kind: .darkMode,
                    title: "Mode Sombre activé",
                    subtitle: "Interface sombre active",
                    symbolName: "moon.fill",
                    actionLabel: "Activer",
                    undoLabel: "Mode clair",
                    estimatedWattsSaved: 0,
                    status: .optimized,
                    isSafeForBatchApply: false
                )
            )
        }

        // 6. Contextual: Apps blocking sleep
        let sleepBlockers = items.filter(\.preventsSleep)
        if !sleepBlockers.isEmpty {
            let names = sleepBlockers.prefix(2).map(\.displayName).joined(separator: ", ")
            advice.append(
                PowerAdviceItem(
                    id: "advice.sleepblockers",
                    kind: .sleepPreventers,
                    title: "\(sleepBlockers.count) app\(sleepBlockers.count > 1 ? "s" : "") empêche\(sleepBlockers.count > 1 ? "nt" : "") la veille",
                    subtitle: "\(names) bloque la mise en veille automatique",
                    symbolName: "moon.zzz.fill",
                    actionLabel: "Voir",
                    undoLabel: nil,
                    estimatedWattsSaved: sleepBlockers.reduce(0) { $0 + $1.estimatedWatts },
                    status: .recommended,
                    isSafeForBatchApply: false
                )
            )
        }

        // 7. Contextual: Accumulated background drain
        let bgItems = items.filter { $0.kind == .background }
        let bgWatts = bgItems.reduce(0.0) { $0 + $1.estimatedWatts }
        if bgItems.count >= 3 && bgWatts >= 0.8 {
            advice.append(
                PowerAdviceItem(
                    id: "advice.bgdrain",
                    kind: .backgroundDrain,
                    title: "Processus de fond cumulés (\(bgItems.count))",
                    subtitle: "Ils représentent ~\(String(format: "%.1f", bgWatts)) W cumulés en arrière-plan",
                    symbolName: "gearshape.2.fill",
                    actionLabel: "Inspecter",
                    undoLabel: nil,
                    estimatedWattsSaved: bgWatts,
                    status: .recommended,
                    isSafeForBatchApply: false
                )
            )
        }

        return advice
    }

    // MARK: - Actions (Apply / Undo)

    public func hasSavedBrightness() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return previousBrightness != nil
    }

    @discardableResult
    public func apply(_ kind: AdviceKind) -> Bool {
        switch kind {
        case .displayBrightness:
            if let current = readDisplayBrightness(), current > 0.52 {
                lock.lock()
                previousBrightness = current
                lock.unlock()
            }
            return setDisplayBrightness(0.50)

        case .bluetooth:
            return setBluetoothPower(false)

        case .wifi:
            return setWiFiPower(false)

        case .lowPowerMode:
            return setLowPowerMode(true)

        case .darkMode:
            return setDarkMode(true)

        case .sleepPreventers, .backgroundDrain, .usbPeripheral:
            return true
        }
    }

    @discardableResult
    public func undo(_ kind: AdviceKind) -> Bool {
        switch kind {
        case .displayBrightness:
            lock.lock()
            let target = previousBrightness
            previousBrightness = nil
            lock.unlock()
            guard let target else { return false }
            return setDisplayBrightness(target)

        case .bluetooth:
            return setBluetoothPower(true)

        case .wifi:
            return setWiFiPower(true)

        case .lowPowerMode:
            return setLowPowerMode(false)

        case .darkMode:
            return setDarkMode(false)

        case .sleepPreventers, .backgroundDrain, .usbPeripheral:
            return true
        }
    }

    // MARK: - Session Presets (Autonomie max / Confort / Perf max)

    /// Estimates instant hardware Watt savings for switching to a preset using the learned ML model.
    public static func estimatedHardwareSavings(
        for preset: SessionPreset,
        state: SystemPowerState,
        learnedParams: LearnedPowerParameters
    ) -> Double {
        switch preset {
        case .maxBattery:
            var saved = 0.0
            if let b = state.displayBrightness, b > preset.targetBrightness + 0.03 {
                saved += learnedParams.estimatedBrightnessSavings(from: b, to: preset.targetBrightness)
            }
            if state.bluetoothPowered == true && state.bluetoothConnectedDevices.isEmpty {
                saved += learnedParams.wBluetooth
            }
            if state.wifiPowered == true && !state.wifiConnected {
                saved += learnedParams.wWifi
            }
            if !state.darkModeEnabled {
                saved += 0.25
            }
            return saved

        case .balanced:
            var saved = 0.0
            if let b = state.displayBrightness, b > preset.targetBrightness + 0.03 {
                saved += learnedParams.estimatedBrightnessSavings(from: b, to: preset.targetBrightness)
            }
            if state.bluetoothPowered == true && state.bluetoothConnectedDevices.isEmpty {
                saved += learnedParams.wBluetooth
            }
            return saved

        case .maxPerformance:
            return 0
        }
    }

    /// Applies instant, zero-password hardware tweaks for the chosen preset and remembers previous settings for clean restoration.
    public func applyPreset(_ preset: SessionPreset) -> PresetApplyReport {
        let state = readSystemState()
        var actions: [String] = []

        switch preset {
        case .maxBattery:
            // Snapshot current brightness once before lowering
            if let currentB = state.displayBrightness {
                lock.lock()
                if presetSnapshot.brightness == nil && currentB > 0.50 {
                    presetSnapshot.brightness = Float(currentB)
                }
                lock.unlock()
                if currentB > preset.targetBrightness + 0.03 {
                    if setDisplayBrightness(Float(preset.targetBrightness)) {
                        actions.append("Écran 45%")
                    }
                }
            }

            if !state.darkModeEnabled {
                if setDarkMode(true) {
                    lock.lock()
                    presetSnapshot.enabledDarkModeByWattMac = true
                    lock.unlock()
                    actions.append("Mode sombre")
                }
            }

            if state.bluetoothPowered == true && state.bluetoothConnectedDevices.isEmpty {
                if setBluetoothPower(false) {
                    lock.lock()
                    presetSnapshot.disabledBluetoothByWattMac = true
                    lock.unlock()
                    actions.append("BT coupé")
                }
            }

            if state.wifiPowered == true && !state.wifiConnected {
                if setWiFiPower(false) {
                    lock.lock()
                    presetSnapshot.disabledWifiByWattMac = true
                    lock.unlock()
                    actions.append("Wi-Fi coupé")
                }
            }

            return PresetApplyReport(
                preset: .maxBattery,
                appliedActions: actions,
                suggestLowPowerToggle: state.lowPowerModeEnabled ? nil : true,
                suggestCleanBackgroundOnly: false,
                suggestCleanAllUnpinned: true
            )

        case .balanced:
            if let currentB = state.displayBrightness {
                lock.lock()
                if presetSnapshot.brightness == nil && currentB > 0.70 {
                    presetSnapshot.brightness = Float(currentB)
                }
                lock.unlock()
                if abs(currentB - preset.targetBrightness) >= 0.06 {
                    if setDisplayBrightness(Float(preset.targetBrightness)) {
                        actions.append("Écran 65%")
                    }
                }
            }

            if state.bluetoothPowered == true && state.bluetoothConnectedDevices.isEmpty {
                if setBluetoothPower(false) {
                    lock.lock()
                    presetSnapshot.disabledBluetoothByWattMac = true
                    lock.unlock()
                    actions.append("BT coupé")
                }
            }

            return PresetApplyReport(
                preset: .balanced,
                appliedActions: actions,
                suggestLowPowerToggle: state.lowPowerModeEnabled ? false : nil,
                suggestCleanBackgroundOnly: true,
                suggestCleanAllUnpinned: false
            )

        case .maxPerformance:
            lock.lock()
            let savedB = presetSnapshot.brightness
            let reenableBT = presetSnapshot.disabledBluetoothByWattMac
            let reenableWifi = presetSnapshot.disabledWifiByWattMac
            let revertDark = presetSnapshot.enabledDarkModeByWattMac
            presetSnapshot = HardwareRestoreSnapshot()
            lock.unlock()

            let targetB = savedB ?? Float(preset.targetBrightness)
            if let currentB = state.displayBrightness, currentB < Double(targetB) - 0.04 {
                if setDisplayBrightness(targetB) {
                    let pct = Int((Double(targetB) * 100.0).rounded())
                    actions.append("Écran \(pct)%")
                }
            }

            if reenableBT && state.bluetoothPowered == false {
                if setBluetoothPower(true) {
                    actions.append("BT réactivé")
                }
            }

            if reenableWifi && state.wifiPowered == false {
                if setWiFiPower(true) {
                    actions.append("Wi-Fi réactivé")
                }
            }

            if revertDark && state.darkModeEnabled {
                if setDarkMode(false) {
                    actions.append("Mode clair")
                }
            }

            return PresetApplyReport(
                preset: .maxPerformance,
                appliedActions: actions,
                suggestLowPowerToggle: state.lowPowerModeEnabled ? false : nil,
                suggestCleanBackgroundOnly: false,
                suggestCleanAllUnpinned: false
            )
        }
    }

    // MARK: - DisplayServices & IOBluetooth Cached Symbols (loaded once, zero per-tick dlopen overhead)

    private typealias DSGetBrightnessFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias DSSetBrightnessFn = @convention(c) (CGDirectDisplayID, Float) -> Int32
    private typealias BTGetPowerFn = @convention(c) () -> Int32
    private typealias BTSetPowerFn = @convention(c) (Int32) -> Void

    private struct CachedPrivateSymbols: @unchecked Sendable {
        let dsGetBrightness: DSGetBrightnessFn?
        let dsSetBrightness: DSSetBrightnessFn?
        let btGetPower: BTGetPowerFn?
        let btSetPower: BTSetPowerFn?

        static let shared = CachedPrivateSymbols()

        private init() {
            var dsGet: DSGetBrightnessFn?
            var dsSet: DSSetBrightnessFn?
            if let dsHandle = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY) {
                if let sym = dlsym(dsHandle, "DisplayServicesGetBrightness") {
                    dsGet = unsafeBitCast(sym, to: DSGetBrightnessFn.self)
                }
                if let sym = dlsym(dsHandle, "DisplayServicesSetBrightness") {
                    dsSet = unsafeBitCast(sym, to: DSSetBrightnessFn.self)
                }
            }

            var btGet: BTGetPowerFn?
            var btSet: BTSetPowerFn?
            if let btHandle = dlopen("/System/Library/Frameworks/IOBluetooth.framework/IOBluetooth", RTLD_LAZY) {
                if let sym = dlsym(btHandle, "IOBluetoothPreferenceGetControllerPowerState") {
                    btGet = unsafeBitCast(sym, to: BTGetPowerFn.self)
                }
                if let sym = dlsym(btHandle, "IOBluetoothPreferenceSetControllerPowerState") {
                    btSet = unsafeBitCast(sym, to: BTSetPowerFn.self)
                }
            }

            self.dsGetBrightness = dsGet
            self.dsSetBrightness = dsSet
            self.btGetPower = btGet
            self.btSetPower = btSet
        }
    }

    private func builtInDisplayID() -> CGDirectDisplayID {
        var displayCount: UInt32 = 0
        var displays = [CGDirectDisplayID](repeating: 0, count: 8)
        if CGGetOnlineDisplayList(8, &displays, &displayCount) == .success {
            for i in 0..<Int(displayCount) {
                if CGDisplayIsBuiltin(displays[i]) != 0 {
                    return displays[i]
                }
            }
        }
        return CGMainDisplayID()
    }

    private func readDisplayBrightness() -> Float? {
        guard let fn = CachedPrivateSymbols.shared.dsGetBrightness else { return nil }
        var value: Float = 0
        let status = fn(builtInDisplayID(), &value)
        guard status == 0, value >= 0, value <= 1.0 else { return nil }
        return value
    }

    private func setDisplayBrightness(_ value: Float) -> Bool {
        guard let fn = CachedPrivateSymbols.shared.dsSetBrightness else { return false }
        let clamped = max(0.05, min(1.0, value))
        return fn(builtInDisplayID(), clamped) == 0
    }

    // MARK: - IOBluetooth (read + toggle without sudo)

    private func readBluetoothState() -> (powered: Bool?, connectedNames: [String]) {
        var powered: Bool? = nil
        if let controller = IOBluetoothHostController.default() {
            powered = (controller.powerState == kBluetoothHCIPowerStateON)
        } else if let fn = CachedPrivateSymbols.shared.btGetPower {
            powered = (fn() == 1)
        }

        var connectedNames: [String] = []
        if powered == true, let paired = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] {
            for device in paired where device.isConnected() {
                connectedNames.append(device.nameOrAddress ?? "Appareil")
            }
        }
        return (powered, connectedNames)
    }

    private func setBluetoothPower(_ enabled: Bool) -> Bool {
        guard let fn = CachedPrivateSymbols.shared.btSetPower else { return false }
        fn(enabled ? 1 : 0)
        return true
    }

    // MARK: - CoreWLAN (Wi-Fi read + toggle without sudo)

    private func readWiFiState() -> (powered: Bool?, connected: Bool) {
        guard let iface = CWWiFiClient.shared().interface() else {
            return (nil, false)
        }
        let powered = iface.powerOn()
        // `serviceActive()` / `rssiValue() != 0` work reliably without requiring Location permission.
        let connected = powered && (iface.serviceActive() || iface.rssiValue() != 0)
        return (powered, connected)
    }

    private func setWiFiPower(_ enabled: Bool) -> Bool {
        guard let iface = CWWiFiClient.shared().interface() else {
            return false
        }
        do {
            try iface.setPower(enabled)
            return true
        } catch {
            return false
        }
    }

    // MARK: - Low Power Mode (native Touch ID / admin prompt via pmset)

    private func setLowPowerMode(_ enabled: Bool) -> Bool {
        let value = enabled ? "1" : "0"
        let script = "do shell script \"/usr/bin/pmset -a lowpowermode \(value)\" with administrator privileges"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script]
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }

    // MARK: - Dark Mode (System Events AppleScript, zero sudo)

    private func readDarkModeEnabled() -> Bool {
        if let global = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain),
           let style = global["AppleInterfaceStyle"] as? String {
            return style == "Dark"
        }
        return UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark"
    }

    private func setDarkMode(_ enabled: Bool) -> Bool {
        let flag = enabled ? "true" : "false"
        let script = "tell application \"System Events\" to tell appearance preferences to set dark mode to \(flag)"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script]
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }
}
