import AppKit
import Foundation
import Observation
import WattMacCore

enum ProcessFilterTab: String, CaseIterable, Identifiable {
    case all
    case application
    case background
    case network
    case advice

    var id: String { rawValue }
}

struct WattHistoryPoint: Identifiable, Equatable {
    let id = UUID()
    let timestamp: Date
    let watts: Double
    let markedClean: Bool
}

/// Main reactive state store driving the StatusItem and Popover UI.
/// Split across focused extensions (`+Scanning`, `+Actions`, `+Network`, `+Permissions`).
@MainActor
@Observable
final class EnergyMonitorStore {
    // MARK: - Public Reactive State

    var battery: BatterySnapshot = .unavailable
    var batteryHistory24h: BatteryHistory24hSummary = .empty
    var showBatteryHistory: Bool = false
    var isRefreshingBatteryHistory: Bool = false
    var usbPower: USBPowerSnapshot = .empty
    var networkSnapshot: NetworkFlowSnapshot = .empty
    var items: [AppEnergyItem] = []
    var adviceItems: [PowerAdviceItem] = []
    var learnedParams: LearnedPowerParameters = .physicalDefaults
    var wattHistory: [WattHistoryPoint] = []

    var frozenIDs: Set<String> = []
    var trustedNetworkIDs: Set<String> = []
    var applyingAdviceIDs: Set<String> = []
    var selectedTab: ProcessFilterTab = .all
    var searchQuery: String = ""
    var isSearchVisible: Bool = false

    /// Expanded network item ID + lazily loaded remote endpoints (`nettop`/`lsof`) & browser tabs.
    var expandedNetworkItemID: String?
    var inspectedEndpointsByID: [String: [NetworkEndpoint]] = [:]
    var browserTabsByID: [String: BrowserTabSnapshot] = [:]
    var isLoadingEndpoints: Bool = false

    /// Persisted whitelist ("Toujours garder") & temporary unchecked set.
    var pinnedIDs: Set<String> = []
    var uncheckedIDs: Set<String> = []

    var lastCleanResult: CleanResult?
    var adviceFeedback: String?
    var activePreset: SessionPreset?
    var applyingPreset: SessionPreset?
    var activePresetReport: PresetApplyReport?
    var isRefreshing: Bool = false
    var isManualRefreshing: Bool = false
    var isPopoverVisible: Bool = false
    var launchAtLoginEnabled: Bool = false
    var permissionsSnapshot: PermissionsSnapshot?
    var showPermissionsSheet: Bool = false
    var lastCalibrationUpdateDate: Date?

    /// Display-only EMA-smoothed power telemetry for buttery-smooth 60/120 Hz UI updates.
    /// Raw physics measurements always flow untouched to `AdaptivePowerModel` and `VampireDetector`.
    var smoothedSystemWatts: Double = 0
    var smoothedAppsWatts: Double = 0
    var smoothedBackgroundWatts: Double = 0
    var smoothedUSBWatts: Double = 0
    var smoothedBaselineWatts: Double = 0
    var smoothedItemWattsByID: [String: Double] = [:]

    var showWattsInMenuBar: Bool {
        didSet { UserDefaults.standard.set(showWattsInMenuBar, forKey: "wattmac.menubar.showWatts") }
    }
    var vampireAlertsEnabled: Bool {
        didSet { UserDefaults.standard.set(vampireAlertsEnabled, forKey: "wattmac.vampire.enabled") }
    }
    var outboundAlertsEnabled: Bool {
        didSet { UserDefaults.standard.set(outboundAlertsEnabled, forKey: "wattmac.outbound.enabled") }
    }
    var autoPilotLowBatteryEnabled: Bool {
        didSet { UserDefaults.standard.set(autoPilotLowBatteryEnabled, forKey: "wattmac.autopilot.lowBatt") }
    }
    var autoPilotPlugInPerfEnabled: Bool {
        didSet { UserDefaults.standard.set(autoPilotPlugInPerfEnabled, forKey: "wattmac.autopilot.plugIn") }
    }

    // MARK: - Services (internal for modular extensions)

    let batteryService = BatteryService()
    let batteryHistoryStore = BatteryHistoryStore()
    let usbService = USBPowerService()
    let processScanner = ProcessScanner()
    let scorer = EnergyScorer()
    let cleaner = ProcessCleaner()
    let whitelistStore = WhitelistStore()
    let networkTrustStore = WhitelistStore(storageKey: "wattmac.network.trusted.v1")
    let adviceService = SystemAdviceService()
    let adaptiveModel = AdaptivePowerModel()
    let vampireDetector = VampireDetector()
    let networkScanner = NetworkFlowScanner()
    let endpointIntelligence = EndpointIntelligence()
    let browserTabInspector = BrowserTabInspector()
    let outboundDetector = OutboundAnomalyDetector()
    let autoPilotEvaluator = AutoPilotEvaluator(lowBatteryThreshold: 20)
    let notifications = NotificationManager()
    let permissionsService = PermissionsService()

    // MARK: - Internal Runtime State

    var wakeObserver: NSObjectProtocol?
    var appActivateObserver: NSObjectProtocol?
    var lastActiveExternalBundleID: String?
    var previousSamples: [Int32: RawProcessSample] = [:]
    var previousBatterySnapshot: BatterySnapshot?
    var lastSystemState: SystemPowerState = SystemPowerState()
    var lastFeatureVector: PowerFeatureVector?
    var lastModelObservationDate: Date = .distantPast
    var lastNetworkScanDate: Date = .distantPast
    var lastPassiveBrowserTabScanDate: Date = .distantPast
    var isScanInFlight: Bool = false
    var iconCache: [String: NSImage] = [:]

    var activePollingTask: Task<Void, Never>?
    var backgroundBatteryTask: Task<Void, Never>?
    var bannerDismissTask: Task<Void, Never>?
    var adviceBannerDismissTask: Task<Void, Never>?

    init() {
        let ud = UserDefaults.standard
        self.showWattsInMenuBar = ud.object(forKey: "wattmac.menubar.showWatts") == nil ? true : ud.bool(forKey: "wattmac.menubar.showWatts")
        self.vampireAlertsEnabled = ud.object(forKey: "wattmac.vampire.enabled") == nil ? true : ud.bool(forKey: "wattmac.vampire.enabled")
        self.outboundAlertsEnabled = ud.object(forKey: "wattmac.outbound.enabled") == nil ? true : ud.bool(forKey: "wattmac.outbound.enabled")
        self.autoPilotLowBatteryEnabled = ud.object(forKey: "wattmac.autopilot.lowBatt") == nil ? true : ud.bool(forKey: "wattmac.autopilot.lowBatt")
        self.autoPilotPlugInPerfEnabled = ud.object(forKey: "wattmac.autopilot.plugIn") == nil ? true : ud.bool(forKey: "wattmac.autopilot.plugIn")

        self.pinnedIDs = whitelistStore.load()
        self.trustedNetworkIDs = networkTrustStore.load()
        self.learnedParams = adaptiveModel.currentParameters()
        self.launchAtLoginEnabled = LoginItemManager.isEnabled

        let currentBundle = Bundle.main.bundleIdentifier ?? "com.wattmac.app"
        if let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier, front != currentBundle {
            self.lastActiveExternalBundleID = front
        }

        let initialBattery = batteryService.readSnapshot()
        self.battery = initialBattery
        self.previousBatterySnapshot = initialBattery
        self.smoothedSystemWatts = initialBattery.systemWatts
        self.smoothedBaselineWatts = initialBattery.systemWatts
        if initialBattery.hasBattery {
            batteryHistoryStore.recordLiveSample(battery: initialBattery)
            self.batteryHistory24h = batteryHistoryStore.build24hSummary(capacityWh: initialBattery.effectiveCapacityWh)
        }
        if initialBattery.systemWatts > 0.1 {
            self.wattHistory.append(WattHistoryPoint(timestamp: Date(), watts: initialBattery.systemWatts, markedClean: false))
        }

        setupNotifications()
        setupWorkspaceObservers()
        startBackgroundMonitor()
        Task {
            await refreshPermissions(autoPresentIfNeeded: true)
        }
        seed24hBatteryHistoryFromSystemLog()
    }

    func seed24hBatteryHistoryFromSystemLog() {
        let histStore = batteryHistoryStore
        let capWh = battery.effectiveCapacityWh
        Task { [weak self] in
            let summary = await Task.detached(priority: .background) { () -> BatteryHistory24hSummary in
                _ = histStore.seedFromSystemPmsetLog()
                return histStore.build24hSummary(capacityWh: capWh)
            }.value
            guard let self else { return }
            self.batteryHistory24h = summary
        }
    }

    func openBatteryHistory() {
        Haptics.tick()
        showBatteryHistory = true
        refreshBatteryHistory24h(reimportSystemLog: batteryHistory24h.samples.count < 4)
    }

    func closeBatteryHistory() {
        showBatteryHistory = false
    }

    func refreshBatteryHistory24h(reimportSystemLog: Bool = true) {
        guard !isRefreshingBatteryHistory else { return }
        isRefreshingBatteryHistory = true
        let histStore = batteryHistoryStore
        let capWh = battery.effectiveCapacityWh
        let currentBatt = battery
        Task { [weak self] in
            let summary = await Task.detached(priority: .userInitiated) { () -> BatteryHistory24hSummary in
                histStore.recordLiveSample(battery: currentBatt)
                if reimportSystemLog {
                    _ = histStore.seedFromSystemPmsetLog()
                }
                return histStore.build24hSummary(capacityWh: capWh)
            }.value
            guard let self else { return }
            self.batteryHistory24h = summary
            self.isRefreshingBatteryHistory = false
        }
    }

    private func setupWorkspaceObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        wakeObserver = nc.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.previousSamples.removeAll()
                self.startBackgroundMonitor()
                if !self.isPopoverVisible {
                    await self.performLightweightBackgroundSample()
                }
            }
        }

        let currentBundle = Bundle.main.bundleIdentifier ?? "com.wattmac.app"
        appActivateObserver = nc.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let bundleID = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
            guard let bundleID, bundleID != currentBundle else { return }
            Task { @MainActor [weak self] in
                self?.lastActiveExternalBundleID = bundleID
            }
        }
    }

    private func setupNotifications() {
        notifications.onFreezeItem = { [weak self] itemID in
            self?.freezeByID(itemID)
        }
        notifications.onQuitItem = { [weak self] itemID in
            self?.quitByID(itemID)
        }
        notifications.onIgnoreItem = { [weak self] itemID in
            self?.vampireDetector.suppress(itemID: itemID)
        }
        notifications.onTrustNetworkItem = { [weak self] itemID in
            self?.trustNetworkItemByID(itemID)
        }
        notifications.configure()
    }

    func prepareForTermination() {
        let nc = NSWorkspace.shared.notificationCenter
        if let obs = wakeObserver { nc.removeObserver(obs); wakeObserver = nil }
        if let obs = appActivateObserver { nc.removeObserver(obs); appActivateObserver = nil }
        cleaner.resumeAllFrozen()
        frozenIDs.removeAll()
        adaptiveModel.flushToDisk()
        batteryHistoryStore.flushToDisk()
    }

    func popoverDidOpen() {
        guard !isPopoverVisible else { return }
        isPopoverVisible = true
        startActivePolling()
    }

    func popoverDidClose() {
        isPopoverVisible = false
        activePollingTask?.cancel()
        activePollingTask = nil
        adaptiveModel.flushToDisk()
        batteryHistoryStore.flushToDisk()
    }

    func refreshNow(userInitiated: Bool = false) {
        Task {
            if userInitiated {
                isManualRefreshing = true
            }
            await performScanCycle(allowModelLearning: true, forceNetworkScan: selectedTab == .network)
            if userInitiated {
                try? await Task.sleep(for: .milliseconds(350))
                isManualRefreshing = false
            }
        }
    }

    var displayedSystemWatts: Double {
        smoothedSystemWatts > 0.05 ? smoothedSystemWatts : battery.systemWatts
    }

    func displayedWatts(for item: AppEnergyItem) -> Double {
        if frozenIDs.contains(item.id) { return 0 }
        return smoothedItemWattsByID[item.id] ?? item.estimatedWatts
    }

    func updateDisplaySmoothing(
        batterySnap: BatterySnapshot,
        scoredItems: [AppEnergyItem],
        usbWattsRaw: Double,
        snapImmediately: Bool = false
    ) {
        let rawApps = scoredItems.filter { $0.kind == .application }.reduce(0.0) { $0 + $1.estimatedWatts }
        let rawBg = scoredItems.filter { $0.kind == .background }.reduce(0.0) { $0 + $1.estimatedWatts }
        let rawSys = batterySnap.systemWatts
        let rawBaseline = max(0, rawSys - rawApps - rawBg - usbWattsRaw)

        if snapImmediately || smoothedSystemWatts <= 0.05 {
            smoothedSystemWatts = rawSys
            smoothedAppsWatts = rawApps
            smoothedBackgroundWatts = rawBg
            smoothedUSBWatts = usbWattsRaw
            smoothedBaselineWatts = rawBaseline
        } else {
            smoothedSystemWatts = adaptiveEMA(current: smoothedSystemWatts, target: rawSys)
            smoothedAppsWatts = adaptiveEMA(current: smoothedAppsWatts, target: rawApps)
            smoothedBackgroundWatts = adaptiveEMA(current: smoothedBackgroundWatts, target: rawBg)
            smoothedUSBWatts = adaptiveEMA(current: smoothedUSBWatts, target: usbWattsRaw)
            smoothedBaselineWatts = max(0, smoothedSystemWatts - smoothedAppsWatts - smoothedBackgroundWatts - smoothedUSBWatts)
        }

        var nextMap: [String: Double] = [:]
        nextMap.reserveCapacity(scoredItems.count)
        for item in scoredItems {
            if frozenIDs.contains(item.id) || snapImmediately {
                nextMap[item.id] = item.estimatedWatts
            } else if let prev = smoothedItemWattsByID[item.id] {
                nextMap[item.id] = adaptiveEMA(current: prev, target: item.estimatedWatts)
            } else {
                nextMap[item.id] = item.estimatedWatts
            }
        }
        smoothedItemWattsByID = nextMap
    }

    private func adaptiveEMA(current: Double, target: Double) -> Double {
        let diff = abs(target - current)
        if diff < 0.02 { return target }
        // React briskly to genuine step changes (> 35% or > 3W) while gliding smoothly through sensor jitter.
        let alpha = (diff > max(3.0, current * 0.35)) ? 0.62 : 0.36
        return current + alpha * (target - current)
    }

    // MARK: - Computed Properties (Power, Processes & Presets)

    var learnedHardwareFloorWatts: Double {
        if learnedParams.sampleCount >= 15 {
            return learnedParams.estimatedHardwareFloorWatts(
                brightness: lastSystemState.displayBrightness,
                bluetoothOn: lastSystemState.bluetoothPowered,
                wifiOn: lastSystemState.wifiPowered
            )
        }
        return max(4.8, battery.estimatedIdleBaselineWatts)
    }

    var visibleItems: [AppEnergyItem] {
        let tabItems: [AppEnergyItem]
        switch selectedTab {
        case .all, .advice, .network:
            tabItems = items
        case .application:
            tabItems = items.filter { $0.kind == .application }
        case .background:
            tabItems = items.filter { $0.kind == .background }
        }

        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return tabItems }
        return tabItems.filter {
            $0.displayName.localizedCaseInsensitiveContains(query)
                || ($0.bundleIdentifier?.localizedCaseInsensitiveContains(query) ?? false)
        }
    }

    var totalItemCount: Int { items.count }
    var applicationCount: Int { items.filter { $0.kind == .application }.count }
    var backgroundCount: Int { items.filter { $0.kind == .background }.count }

    var appsTotalWatts: Double {
        items.filter { $0.kind == .application }.reduce(0) { $0 + $1.estimatedWatts }
    }

    var backgroundTotalWatts: Double {
        items.filter { $0.kind == .background }.reduce(0) { $0 + $1.estimatedWatts }
    }

    var usbTotalWatts: Double {
        guard usbPower.hasExternalDevices else { return 0 }
        let raw = learnedParams.sampleCount >= 20
            ? learnedParams.estimatedUSBWatts(allocatedWatts: usbPower.totalAllocatedWatts)
            : usbPower.totalEstimatedWatts
        if battery.systemWatts > 0.2 {
            let remainingBudget = max(0, battery.systemWatts - appsTotalWatts - backgroundTotalWatts - 1.8)
            return min(raw, remainingBudget)
        }
        return raw
    }

    var systemBaselineWatts: Double {
        let accounted = appsTotalWatts + backgroundTotalWatts + usbTotalWatts
        return max(0, battery.systemWatts - accounted)
    }

    var cleanableItemsInCurrentTab: [AppEnergyItem] {
        visibleItems.filter { !$0.isProtected && !pinnedIDs.contains($0.id) }
    }

    var allCleanableItems: [AppEnergyItem] {
        items.filter { !$0.isProtected && !pinnedIDs.contains($0.id) }
    }

    var allCleanableWatts: Double {
        allCleanableItems.reduce(0) { $0 + $1.estimatedWatts }
    }

    var cleanableBackgroundItems: [AppEnergyItem] {
        items.filter { $0.kind == .background && !$0.isProtected && !pinnedIDs.contains($0.id) }
    }

    var cleanableBackgroundWatts: Double {
        cleanableBackgroundItems.reduce(0) { $0 + $1.estimatedWatts }
    }

    var maxBatteryPresetSavingsWatts: Double {
        SystemAdviceService.estimatedHardwareSavings(for: .maxBattery, state: lastSystemState, learnedParams: learnedParams)
    }

    var balancedPresetSavingsWatts: Double {
        SystemAdviceService.estimatedHardwareSavings(for: .balanced, state: lastSystemState, learnedParams: learnedParams)
    }

    var selectedForCleanItems: [AppEnergyItem] {
        cleanableItemsInCurrentTab.filter { !uncheckedIDs.contains($0.id) }
    }

    var selectedEstimatedWatts: Double {
        selectedForCleanItems.reduce(0) { $0 + $1.estimatedWatts }
    }

    var selectedPercentOfTotal: Int {
        guard battery.systemWatts > 0.1 else { return 0 }
        return Int((min(selectedEstimatedWatts / battery.systemWatts, 0.90) * 100.0).rounded())
    }

    var selectedPercentPerMinute: Double? {
        guard selectedEstimatedWatts >= 0.05 else { return nil }
        return battery.percentPerMinute(forWatts: selectedEstimatedWatts)
    }

    func percentPerMinute(for item: AppEnergyItem) -> Double? {
        guard battery.hasBattery else { return nil }
        let watts = displayedWatts(for: item)
        if watts < 0.05 {
            return battery.effectiveCapacityWh != nil ? 0.0 : nil
        }
        return battery.percentPerMinute(forWatts: watts)
    }

    var selectedProjectedWatts: Double {
        guard battery.systemWatts > 0.1 else { return 0 }
        let floor = min(learnedHardwareFloorWatts, battery.systemWatts)
        return max(floor, battery.systemWatts - selectedEstimatedWatts)
    }

    var selectedGainMinutes: Int? {
        battery.estimatedGainMinutes(savingWatts: selectedEstimatedWatts, floorWattsOverride: learnedHardwareFloorWatts)
    }

    func gainMinutes(for item: AppEnergyItem) -> Int? {
        battery.estimatedGainMinutes(savingWatts: item.estimatedWatts, floorWattsOverride: learnedHardwareFloorWatts)
    }

    var recommendedAdvice: [PowerAdviceItem] { adviceItems.filter { $0.status == .recommended } }
    var optionalAdvice: [PowerAdviceItem] { adviceItems.filter { $0.status == .optional } }
    var optimizedAdvice: [PowerAdviceItem] { adviceItems.filter { $0.status == .optimized } }
    var recommendedAdviceCount: Int { recommendedAdvice.count }
    var batchApplicableAdvice: [PowerAdviceItem] { recommendedAdvice.filter(\.isSafeForBatchApply) }
    var batchAdviceWatts: Double { batchApplicableAdvice.reduce(0) { $0 + $1.estimatedWattsSaved } }

    var batchAdviceGainMinutes: Int? {
        battery.estimatedGainMinutes(
            savingWatts: batchAdviceWatts,
            floorWattsOverride: max(1.8, learnedHardwareFloorWatts - batchAdviceWatts)
        )
    }

    var menuBarLabelText: String {
        if !battery.hasBattery {
            return battery.systemWatts >= 0.1 ? battery.formattedWatts : "WattMac"
        }
        if showWattsInMenuBar && battery.systemWatts >= 0.1 {
            return String(format: "%.1fW", battery.systemWatts)
        }
        return "\(battery.percentage)%"
    }

    var menuBarSymbolName: String {
        switch battery.state {
        case .charging: return "bolt.batteryblock.fill"
        case .charged: return "battery.100percent"
        case .acPower: return "bolt.fill"
        case .battery, .unknown:
            if battery.percentage >= 75 { return "battery.100percent" }
            if battery.percentage >= 50 { return "battery.75percent" }
            if battery.percentage >= 25 { return "battery.50percent" }
            return "battery.25percent"
        }
    }

    // MARK: - Bounded Icon Cache

    func cachedIcon(id: String, kind: ProcessKind, bundleIdentifier: String?, primaryPID: Int32, bundlePath: String?) -> NSImage? {
        if let cached = iconCache[id] {
            return cached
        }
        var image: NSImage?
        if kind == .application || bundleIdentifier != nil {
            if let app = NSRunningApplication(processIdentifier: primaryPID), let appIcon = app.icon {
                image = appIcon
            } else if let path = bundlePath, path.hasSuffix(".app") {
                image = NSWorkspace.shared.icon(forFile: path)
            }
        }
        if let image {
            iconCache[id] = image
        }
        return image
    }

    func icon(for item: AppEnergyItem) -> NSImage? {
        cachedIcon(id: item.id, kind: item.kind, bundleIdentifier: item.bundleIdentifier, primaryPID: item.primaryPID, bundlePath: item.bundlePath)
    }

    func pruneIconCache(activeIDs: Set<String>) {
        if iconCache.count > 100 {
            iconCache = iconCache.filter { activeIDs.contains($0.key) }
        }
    }
}
