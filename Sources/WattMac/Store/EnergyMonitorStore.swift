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
/// Active process polling ONLY runs while the popover is visible (zero idle battery drain),
/// while a lightweight 45s background tick keeps the menu bar fresh, calibrates the ML model,
/// watches for sustained "vampires", and drives Auto-Pilot transitions.
@MainActor
@Observable
final class EnergyMonitorStore {
    // MARK: - Public State

    var battery: BatterySnapshot = .unavailable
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

    /// Persisted whitelist ("Toujours garder").
    var pinnedIDs: Set<String> = []
    /// Items temporarily unchecked by the user in the current session.
    var uncheckedIDs: Set<String> = []

    var lastCleanResult: CleanResult?
    var adviceFeedback: String?
    var activePreset: SessionPreset?
    var applyingPreset: SessionPreset?
    var activePresetReport: PresetApplyReport?
    var isRefreshing: Bool = false
    var isPopoverVisible: Bool = false
    var launchAtLoginEnabled: Bool = false
    var permissionsSnapshot: PermissionsSnapshot?
    var showPermissionsSheet: Bool = false
    var lastCalibrationUpdateDate: Date?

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

    // MARK: - Services

    private let batteryService = BatteryService()
    private let usbService = USBPowerService()
    private let processScanner = ProcessScanner()
    private let scorer = EnergyScorer()
    private let cleaner = ProcessCleaner()
    private let whitelistStore = WhitelistStore()
    private let networkTrustStore = WhitelistStore(storageKey: "wattmac.network.trusted.v1")
    private let adviceService = SystemAdviceService()
    private let adaptiveModel = AdaptivePowerModel()
    private let vampireDetector = VampireDetector()
    private let networkScanner = NetworkFlowScanner()
    private let outboundDetector = OutboundAnomalyDetector()
    private let autoPilotEvaluator = AutoPilotEvaluator(lowBatteryThreshold: 20)
    let notifications = NotificationManager()
    let permissionsService = PermissionsService()

    private var wakeObserver: NSObjectProtocol?
    private var previousSamples: [Int32: RawProcessSample] = [:]
    private var previousBatterySnapshot: BatterySnapshot?
    private var lastSystemState: SystemPowerState = SystemPowerState()
    private var lastFeatureVector: PowerFeatureVector?
    private var lastModelObservationDate: Date = .distantPast
    private var iconCache: [String: NSImage] = [:]

    private var activePollingTask: Task<Void, Never>?
    private var backgroundBatteryTask: Task<Void, Never>?
    private var bannerDismissTask: Task<Void, Never>?
    private var adviceBannerDismissTask: Task<Void, Never>?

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

        let initialBattery = batteryService.readSnapshot()
        self.battery = initialBattery
        self.previousBatterySnapshot = initialBattery
        if initialBattery.systemWatts > 0.1 {
            self.wattHistory.append(WattHistoryPoint(timestamp: Date(), watts: initialBattery.systemWatts, markedClean: false))
        }

        setupNotifications()
        setupSleepWakeObserver()
        startBackgroundMonitor()
        Task {
            await refreshPermissions(autoPresentIfNeeded: true)
        }
    }

    private func setupSleepWakeObserver() {
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Clear stale pre-sleep samples so post-wake calibration never ingests a multi-hour dt,
                // then restart the background calibration loop cleanly.
                self.previousSamples.removeAll()
                self.startBackgroundMonitor()
                await self.performLightweightBackgroundSample()
            }
        }
    }

    func refreshPermissions(autoPresentIfNeeded: Bool = false) async {
        let snap = await permissionsService.inspect()
        self.permissionsSnapshot = snap
        self.launchAtLoginEnabled = snap.launchAtLoginEnabled
        if autoPresentIfNeeded {
            let hasDismissedOnce = UserDefaults.standard.bool(forKey: "wattmac.permissions.dismissed.v1")
            if snap.hasMissingRequiredSetup && (!hasDismissedOnce || snap.isQuarantined || snap.isTranslocated) {
                self.showPermissionsSheet = true
            }
        }
    }

    func dismissPermissionsSheet() {
        UserDefaults.standard.set(true, forKey: "wattmac.permissions.dismissed.v1")
        showPermissionsSheet = false
    }

    func openPermissionsSheet() {
        showPermissionsSheet = true
        Task {
            await refreshPermissions(autoPresentIfNeeded: false)
        }
    }

    func requestNotificationsPermission() {
        Task {
            await permissionsService.requestNotifications()
            await refreshPermissions(autoPresentIfNeeded: false)
        }
    }

    func requestBluetoothPermission() {
        permissionsService.requestBluetooth { [weak self] in
            Task { @MainActor [weak self] in
                await self?.refreshPermissions(autoPresentIfNeeded: false)
            }
        }
    }

    func requestAutomationPermission() {
        permissionsService.requestAutomation()
        Task {
            try? await Task.sleep(for: .milliseconds(400))
            await refreshPermissions(autoPresentIfNeeded: false)
        }
    }

    func copyQuarantineCommand() {
        guard let cmd = permissionsSnapshot?.quarantineCommand else { return }
        permissionsService.copyQuarantineCommand(cmd)
        Haptics.tick()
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
        if let obs = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            wakeObserver = nil
        }
        cleaner.resumeAllFrozen()
        frozenIDs.removeAll()
        adaptiveModel.flushToDisk()
    }

    func toggleLaunchAtLogin() {
        launchAtLoginEnabled = LoginItemManager.setEnabled(!launchAtLoginEnabled)
    }

    func resetCalibration() {
        adaptiveModel.reset()
        learnedParams = adaptiveModel.currentParameters()
        showAdviceFeedback("Calibration réinitialisée")
        refreshNow()
    }

    // MARK: - Learned Hardware Floor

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

    // MARK: - Computed Properties (Processes)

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

    var applicationCount: Int {
        items.filter { $0.kind == .application }.count
    }

    var backgroundCount: Int {
        items.filter { $0.kind == .background }.count
    }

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
        SystemAdviceService.estimatedHardwareSavings(
            for: .maxBattery,
            state: lastSystemState,
            learnedParams: learnedParams
        )
    }

    var balancedPresetSavingsWatts: Double {
        SystemAdviceService.estimatedHardwareSavings(
            for: .balanced,
            state: lastSystemState,
            learnedParams: learnedParams
        )
    }

    var selectedForCleanItems: [AppEnergyItem] {
        cleanableItemsInCurrentTab.filter { !uncheckedIDs.contains($0.id) }
    }

    var selectedEstimatedWatts: Double {
        selectedForCleanItems.reduce(0) { $0 + $1.estimatedWatts }
    }

    var selectedPercentOfTotal: Int {
        guard battery.systemWatts > 0.1 else { return 0 }
        let pct = min(selectedEstimatedWatts / battery.systemWatts, 0.90) * 100.0
        return Int(pct.rounded())
    }

    var selectedProjectedWatts: Double {
        guard battery.systemWatts > 0.1 else { return 0 }
        let floor = min(learnedHardwareFloorWatts, battery.systemWatts)
        return max(floor, battery.systemWatts - selectedEstimatedWatts)
    }

    var selectedGainMinutes: Int? {
        battery.estimatedGainMinutes(
            savingWatts: selectedEstimatedWatts,
            floorWattsOverride: learnedHardwareFloorWatts
        )
    }

    func gainMinutes(for item: AppEnergyItem) -> Int? {
        battery.estimatedGainMinutes(
            savingWatts: item.estimatedWatts,
            floorWattsOverride: learnedHardwareFloorWatts
        )
    }

    // MARK: - Computed Properties (Advice)

    var recommendedAdvice: [PowerAdviceItem] {
        adviceItems.filter { $0.status == .recommended }
    }

    var optionalAdvice: [PowerAdviceItem] {
        adviceItems.filter { $0.status == .optional }
    }

    var optimizedAdvice: [PowerAdviceItem] {
        adviceItems.filter { $0.status == .optimized }
    }

    var recommendedAdviceCount: Int {
        recommendedAdvice.count
    }

    var batchApplicableAdvice: [PowerAdviceItem] {
        recommendedAdvice.filter(\.isSafeForBatchApply)
    }

    var batchAdviceWatts: Double {
        batchApplicableAdvice.reduce(0) { $0 + $1.estimatedWattsSaved }
    }

    var batchAdviceGainMinutes: Int? {
        battery.estimatedGainMinutes(
            savingWatts: batchAdviceWatts,
            floorWattsOverride: max(1.8, learnedHardwareFloorWatts - batchAdviceWatts)
        )
    }

    // MARK: - Menu Bar Appearance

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
        case .charging:
            return "bolt.batteryblock.fill"
        case .charged:
            return "battery.100percent"
        case .acPower:
            return "bolt.fill"
        case .battery, .unknown:
            if battery.percentage >= 75 { return "battery.100percent" }
            if battery.percentage >= 50 { return "battery.75percent" }
            if battery.percentage >= 25 { return "battery.50percent" }
            return "battery.25percent"
        }
    }

    // MARK: - Lifecycle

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
    }

    func refreshNow() {
        Task {
            await performScanCycle(allowModelLearning: true)
        }
    }

    // MARK: - Selection, Whitelist & Freeze

    func isCheckedForClean(_ item: AppEnergyItem) -> Bool {
        guard !item.isProtected && !pinnedIDs.contains(item.id) && !frozenIDs.contains(item.id) else {
            return false
        }
        return !uncheckedIDs.contains(item.id)
    }

    func toggleChecked(_ item: AppEnergyItem) {
        guard !item.isProtected && !pinnedIDs.contains(item.id) else { return }
        if uncheckedIDs.contains(item.id) {
            uncheckedIDs.remove(item.id)
        } else {
            uncheckedIDs.insert(item.id)
        }
    }

    func selectAllCleanableInCurrentTab() {
        for item in cleanableItemsInCurrentTab {
            uncheckedIDs.remove(item.id)
        }
    }

    func deselectAllInCurrentTab() {
        for item in cleanableItemsInCurrentTab {
            uncheckedIDs.insert(item.id)
        }
    }

    func isPinned(_ item: AppEnergyItem) -> Bool {
        pinnedIDs.contains(item.id)
    }

    func togglePin(_ item: AppEnergyItem) {
        Haptics.tick()
        pinnedIDs = whitelistStore.toggle(item.id)
        if pinnedIDs.contains(item.id) {
            uncheckedIDs.insert(item.id)
        } else {
            uncheckedIDs.remove(item.id)
        }
    }

    func isFrozen(_ item: AppEnergyItem) -> Bool {
        frozenIDs.contains(item.id)
    }

    func toggleFreeze(_ item: AppEnergyItem) {
        Haptics.tick()
        if frozenIDs.contains(item.id) {
            _ = cleaner.resume(itemID: item.id, fallbackPIDs: item.allPIDs)
            frozenIDs = cleaner.frozenItemIDs
            showCleanBanner(
                CleanResult(
                    closedNames: [],
                    skippedNames: [],
                    failures: [],
                    wattsBefore: battery.systemWatts,
                    estimatedWattsSaved: 0
                )
            )
            showAdviceFeedback("\(item.displayName) reprise ▶")
            schedulePostCleanRefresh()
        } else {
            let wattsBefore = battery.systemWatts
            let predictedCPUWatts = item.cpuPercent * (learnedParams.wCpuPerCore / 100.0)
                + item.wakeupsPerSec * (learnedParams.wWakeupsPerK / 1000.0)

            switch cleaner.freeze(item: item) {
            case .success:
                frozenIDs = cleaner.frozenItemIDs
                uncheckedIDs.insert(item.id)
                recordSparklinePoint(watts: battery.systemWatts, markedClean: true)
                showAdviceFeedback("\(item.displayName) gelée ❄️ (0% CPU)")
                schedulePostCleanRefresh()
                scheduleCausalAppDelta(appID: item.id, predictedCPUWatts: predictedCPUWatts, wattsBefore: wattsBefore)
            case .failure(let err):
                showAdviceFeedback(err.reason)
            }
        }
    }

    func resumeAllFrozen() {
        guard !frozenIDs.isEmpty else { return }
        Haptics.tick()
        cleaner.resumeAllFrozen()
        frozenIDs = cleaner.frozenItemIDs
        showAdviceFeedback("Toutes les apps gelées ont repris")
        schedulePostCleanRefresh()
    }

    func freezeByID(_ itemID: String) {
        if let item = items.first(where: { $0.id == itemID }), !isFrozen(item) {
            toggleFreeze(item)
        } else if let netItem = networkSnapshot.items.first(where: { $0.id == itemID }) {
            toggleFreezeNetworkItem(netItem)
        }
    }

    func quitByID(_ itemID: String) {
        if let item = items.first(where: { $0.id == itemID }) {
            quitSingle(item, mode: .graceful)
        } else if let netItem = networkSnapshot.items.first(where: { $0.id == itemID }) {
            quitNetworkItem(netItem, mode: .graceful)
        }
    }

    // MARK: - Network Flow Actions

    func toggleTrustNetworkItem(_ item: AppNetworkFlowItem) {
        Haptics.tick()
        trustedNetworkIDs = networkTrustStore.toggle(item.id)
        let trusted = trustedNetworkIDs.contains(item.id)
        showAdviceFeedback(trusted ? "\(item.displayName) approuvé pour les envois" : "\(item.displayName) retiré des apps approuvées")
        refreshNow()
    }

    func trustNetworkItemByID(_ itemID: String) {
        trustedNetworkIDs = networkTrustStore.toggle(itemID)
        refreshNow()
    }

    func toggleFreezeNetworkItem(_ item: AppNetworkFlowItem) {
        let energyProxy = AppEnergyItem(
            id: item.id, displayName: item.displayName, bundleIdentifier: item.bundleIdentifier,
            bundlePath: item.bundlePath, primaryPID: item.primaryPID, allPIDs: item.allPIDs,
            kind: item.kind, cpuPercent: 0, wakeupsPerSec: 0, diskBytesPerSec: 0, memoryBytes: 0,
            energyScore: 0, energyShare: 0, percentOfTotalDraw: 0, estimatedWatts: 0,
            impactLevel: .low, preventsSleep: false, isFrontmost: item.isFrontmost, isProtected: item.isProtected
        )
        toggleFreeze(energyProxy)
    }

    func quitNetworkItem(_ item: AppNetworkFlowItem, mode: TerminationMode) {
        let energyProxy = AppEnergyItem(
            id: item.id, displayName: item.displayName, bundleIdentifier: item.bundleIdentifier,
            bundlePath: item.bundlePath, primaryPID: item.primaryPID, allPIDs: item.allPIDs,
            kind: item.kind, cpuPercent: 0, wakeupsPerSec: 0, diskBytesPerSec: 0, memoryBytes: 0,
            energyScore: 0, energyShare: 0, percentOfTotalDraw: 0, estimatedWatts: 0,
            impactLevel: .low, preventsSleep: false, isFrontmost: item.isFrontmost, isProtected: item.isProtected
        )
        quitSingle(energyProxy, mode: mode)
    }

    func freezeAllAlertingNetworkItems() {
        let targets = networkSnapshot.items.filter { $0.anomalyLevel == .alert && !$0.isProtected && !frozenIDs.contains($0.id) }
        guard !targets.isEmpty else { return }
        Haptics.success()
        for item in targets {
            toggleFreezeNetworkItem(item)
        }
    }

    func resetNetworkSession() {
        Haptics.tick()
        outboundDetector.resetSession()
        networkSnapshot = .empty
        refreshNow()
    }

    func icon(forNetworkItem item: AppNetworkFlowItem) -> NSImage? {
        if let cached = iconCache[item.id] {
            return cached
        }
        var image: NSImage?
        if item.kind == .application || item.bundleIdentifier != nil {
            if let app = NSRunningApplication(processIdentifier: item.primaryPID), let appIcon = app.icon {
                image = appIcon
            } else if let path = item.bundlePath, path.hasSuffix(".app") {
                image = NSWorkspace.shared.icon(forFile: path)
            }
        }
        if let image {
            iconCache[item.id] = image
        }
        return image
    }

    // MARK: - Advice Actions

    func applyAdvice(_ item: PowerAdviceItem) {
        switch item.kind {
        case .sleepPreventers:
            selectedTab = .all
            return
        case .backgroundDrain:
            selectedTab = .background
            return
        default:
            break
        }

        Haptics.tick()
        applyingAdviceIDs.insert(item.id)
        let service = adviceService
        let battSvc = batteryService
        let model = adaptiveModel
        let kind = item.kind
        let title = item.title
        let id = item.id
        let beforeFeatures = lastFeatureVector
        let beforeWatts = battery.systemWatts

        Task {
            let ok = await Task.detached(priority: .userInitiated) {
                service.apply(kind)
            }.value

            self.applyingAdviceIDs.remove(id)
            if ok {
                self.showAdviceFeedback("Appliqué : \(title)")
                try? await Task.sleep(for: .milliseconds(400))
                await self.performScanCycle(allowModelLearning: false)

                if let beforeFeatures, beforeWatts >= 1.5,
                   kind == .displayBrightness || kind == .bluetooth || kind == .wifi {
                    try? await Task.sleep(for: .seconds(2.2))
                    let afterFeatures = self.lastFeatureVector
                    let afterWatts = await Task.detached(priority: .utility) {
                        battSvc.readSnapshot().systemWatts
                    }.value
                    if let afterFeatures, afterWatts >= 1.0 {
                        await Task.detached(priority: .utility) {
                            model.recordCausalHardwareDelta(
                                featuresBefore: beforeFeatures,
                                featuresAfter: afterFeatures,
                                wattsBefore: beforeWatts,
                                wattsAfter: afterWatts
                            )
                        }.value
                        self.learnedParams = model.currentParameters()
                    }
                }
            } else {
                self.showAdviceFeedback("Action annulée ou non disponible")
            }
        }
    }

    func undoAdvice(_ item: PowerAdviceItem) {
        Haptics.tick()
        applyingAdviceIDs.insert(item.id)
        let service = adviceService
        let kind = item.kind
        let id = item.id

        Task {
            let ok = await Task.detached(priority: .userInitiated) {
                service.undo(kind)
            }.value

            self.applyingAdviceIDs.remove(id)
            if ok {
                self.showAdviceFeedback("Paramètre restauré")
            }
            try? await Task.sleep(for: .milliseconds(350))
            await self.performScanCycle(allowModelLearning: false)
        }
    }

    func applyAllSafeAdvice() {
        let targets = batchApplicableAdvice
        guard !targets.isEmpty else { return }

        Haptics.success()
        for item in targets {
            applyingAdviceIDs.insert(item.id)
        }

        let service = adviceService
        let battSvc = batteryService
        let model = adaptiveModel
        let kinds = targets.map(\.kind)
        let ids = targets.map(\.id)
        let beforeFeatures = lastFeatureVector
        let beforeWatts = battery.systemWatts

        Task {
            let appliedCount = await Task.detached(priority: .userInitiated) { () -> Int in
                var count = 0
                for kind in kinds {
                    if service.apply(kind) {
                        count += 1
                    }
                }
                return count
            }.value

            for id in ids {
                self.applyingAdviceIDs.remove(id)
            }

            if appliedCount > 0 {
                self.showAdviceFeedback("\(appliedCount) conseil\(appliedCount > 1 ? "s" : "") appliqué\(appliedCount > 1 ? "s" : "")")
            }
            try? await Task.sleep(for: .milliseconds(450))
            await self.performScanCycle(allowModelLearning: false)

            if appliedCount > 0, let beforeFeatures, beforeWatts >= 1.5 {
                try? await Task.sleep(for: .seconds(2.2))
                let afterFeatures = self.lastFeatureVector
                let afterWatts = await Task.detached(priority: .utility) {
                    battSvc.readSnapshot().systemWatts
                }.value
                if let afterFeatures, afterWatts >= 1.0 {
                    await Task.detached(priority: .utility) {
                        model.recordCausalHardwareDelta(
                            featuresBefore: beforeFeatures,
                            featuresAfter: afterFeatures,
                            wattsBefore: beforeWatts,
                            wattsAfter: afterWatts
                        )
                    }.value
                    self.learnedParams = model.currentParameters()
                }
            }
        }
    }

    func dismissAdviceFeedback() {
        adviceBannerDismissTask?.cancel()
        adviceFeedback = nil
    }

    // MARK: - Session Presets

    func selectPreset(_ preset: SessionPreset, triggeredByAutoPilot: Bool = false) {
        if !triggeredByAutoPilot {
            Haptics.success()
        }
        applyingPreset = preset
        let service = adviceService
        let battSvc = batteryService
        let model = adaptiveModel
        let beforeFeatures = lastFeatureVector
        let beforeWatts = battery.systemWatts

        Task {
            let report = await Task.detached(priority: .userInitiated) {
                service.applyPreset(preset)
            }.value

            self.applyingPreset = nil
            self.activePreset = preset
            if !triggeredByAutoPilot {
                self.activePresetReport = report
            }

            try? await Task.sleep(for: .milliseconds(400))
            await self.performScanCycle(allowModelLearning: false)

            if !report.appliedActions.isEmpty, let beforeFeatures, beforeWatts >= 1.5 {
                try? await Task.sleep(for: .seconds(2.2))
                let afterFeatures = self.lastFeatureVector
                let afterWatts = await Task.detached(priority: .utility) {
                    battSvc.readSnapshot().systemWatts
                }.value
                if let afterFeatures, afterWatts >= 1.0 {
                    await Task.detached(priority: .utility) {
                        model.recordCausalHardwareDelta(
                            featuresBefore: beforeFeatures,
                            featuresAfter: afterFeatures,
                            wattsBefore: beforeWatts,
                            wattsAfter: afterWatts
                        )
                    }.value
                    self.learnedParams = model.currentParameters()
                }
            }
        }
    }

    func toggleLowPowerFromPreset(_ enable: Bool) {
        Haptics.tick()
        let service = adviceService
        Task {
            let ok = await Task.detached(priority: .userInitiated) {
                enable ? service.apply(.lowPowerMode) : service.undo(.lowPowerMode)
            }.value
            if ok {
                self.activePresetReport = nil
                self.showAdviceFeedback(enable ? "Mode Économie d’énergie activé" : "Mode Économie d’énergie désactivé")
            }
            try? await Task.sleep(for: .milliseconds(350))
            await self.performScanCycle(allowModelLearning: false)
        }
    }

    func cleanBackgroundFromPreset() {
        let targets = cleanableBackgroundItems
        guard !targets.isEmpty else { return }
        activePresetReport = nil
        runClean(targets: targets, mode: .graceful)
    }

    func cleanAllFromPreset() {
        let targets = allCleanableItems
        guard !targets.isEmpty else { return }
        activePresetReport = nil
        runClean(targets: targets, mode: .graceful)
    }

    func dismissPresetReport() {
        activePresetReport = nil
    }

    // MARK: - Cleaning Actions

    func quitSingle(_ item: AppEnergyItem, mode: TerminationMode = .graceful) {
        Haptics.tick()
        let wattsBefore = battery.systemWatts
        let predictedCPUWatts = item.cpuPercent * (learnedParams.wCpuPerCore / 100.0)
            + item.wakeupsPerSec * (learnedParams.wWakeupsPerK / 1000.0)
        let outcome = cleaner.terminate(item: item, mode: mode)
        switch outcome {
        case .success:
            frozenIDs = cleaner.frozenItemIDs
            recordSparklinePoint(watts: wattsBefore, markedClean: true)
            showCleanBanner(
                CleanResult(
                    closedNames: [item.displayName],
                    wattsBefore: wattsBefore,
                    estimatedWattsSaved: item.estimatedWatts
                )
            )
            items.removeAll { $0.id == item.id }
            schedulePostCleanRefresh()
            scheduleCausalAppDelta(appID: item.id, predictedCPUWatts: predictedCPUWatts, wattsBefore: wattsBefore)
        case .failure(let failure):
            showCleanBanner(
                CleanResult(
                    closedNames: [],
                    failures: [failure],
                    wattsBefore: wattsBefore,
                    estimatedWattsSaved: 0
                )
            )
        }
    }

    func cleanSelected(mode: TerminationMode = .graceful) {
        let targets = selectedForCleanItems
        guard !targets.isEmpty else { return }
        runClean(targets: targets, mode: mode)
    }

    func cleanAllUnpinned(mode: TerminationMode = .graceful) {
        let targets = cleanableItemsInCurrentTab
        guard !targets.isEmpty else { return }
        runClean(targets: targets, mode: mode)
    }

    func dismissBanner() {
        bannerDismissTask?.cancel()
        lastCleanResult = nil
    }

    // MARK: - Icons

    func icon(for item: AppEnergyItem) -> NSImage? {
        if let cached = iconCache[item.id] {
            return cached
        }
        var image: NSImage?
        if item.kind == .application || item.bundleIdentifier != nil {
            if let app = NSRunningApplication(processIdentifier: item.primaryPID), let appIcon = app.icon {
                image = appIcon
            } else if let path = item.bundlePath, path.hasSuffix(".app") {
                image = NSWorkspace.shared.icon(forFile: path)
            }
        }
        if let image {
            iconCache[item.id] = image
        }
        return image
    }

    // MARK: - Private Polling, Vampire Watch & Auto-Pilot Loops

    private func startBackgroundMonitor() {
        backgroundBatteryTask?.cancel()
        backgroundBatteryTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled, let self else { break }
                if !self.isPopoverVisible {
                    await self.performLightweightBackgroundSample()
                }
            }
        }
    }

    /// Takes a clean 2-second aligned (t=0, t=2s) measurement pair once per minute while idle:
    /// CPU, wakeups, disk I/O, and averaged Watts are synchronized on the exact same 2s window,
    /// eliminating temporal attenuation bias at ~0.01% CPU cost.
    private func performLightweightBackgroundSample() async {
        let currentFrozen = frozenIDs
        let currentTrustedNet = trustedNetworkIDs
        let watchOutbound = outboundAlertsEnabled
        let batterySvc = batteryService
        let usbSvc = usbService
        let scanner = processScanner
        let netScanner = networkScanner
        let netDetector = outboundDetector
        let scorer = scorer
        let adviceSvc = adviceService
        let model = adaptiveModel

        // t = 0 baseline sample
        let t0 = await Task.detached(priority: .background) { () -> (BatterySnapshot, [RawProcessSample]) in
            if watchOutbound {
                let net0 = netScanner.captureNetworkSamples()
                _ = netDetector.analyze(
                    networkSamples: net0,
                    processSamples: [],
                    runningApps: [],
                    trustedIDs: currentTrustedNet,
                    frozenIDs: currentFrozen
                )
            }
            return (batterySvc.readSnapshot(), scanner.captureUserProcessSamples())
        }.value

        // Thread sleeps 2 seconds (0% CPU) so CPU & network deltas align with instantaneous Watts.
        try? await Task.sleep(for: .seconds(2))
        guard !Task.isCancelled && !isPopoverVisible else { return }

        let runningApps = processScanner.captureRunningApps()
        let prevMap = Dictionary(uniqueKeysWithValues: t0.1.map { ($0.pid, $0) })
        let batt0Watts = t0.0.systemWatts

        let result = await Task.detached(priority: .background) { () -> (BatterySnapshot, USBPowerSnapshot, [RawProcessSample], [AppEnergyItem], SystemPowerState, LearnedPowerParameters, Bool, NetworkFlowSnapshot?, [OutboundFlowAlert]) in
            let batt1 = batterySvc.readSnapshot()
            let usbSnap = usbSvc.readSnapshot()
            let samples1 = scanner.captureUserProcessSamples()
            let sysState = adviceSvc.readSystemState()

            var netSnap: NetworkFlowSnapshot? = nil
            var netAlerts: [OutboundFlowAlert] = []
            if watchOutbound {
                let net1 = netScanner.captureNetworkSamples()
                let analysis = netDetector.analyze(
                    networkSamples: net1,
                    processSamples: samples1,
                    runningApps: runningApps,
                    trustedIDs: currentTrustedNet,
                    frozenIDs: currentFrozen
                )
                netSnap = analysis.snapshot
                netAlerts = analysis.alerts
            }

            let avgWatts = (batt0Watts > 0.5 && batt1.systemWatts > 0.5)
                ? 0.5 * (batt0Watts + batt1.systemWatts)
                : batt1.systemWatts

            let isFastCharging = (batt1.state == .charging && batt1.batteryFlowWatts > 4.0)
            let stateWeight = batt1.isOnBattery ? 1.0 : 0.45

            var didObserveModel = false
            if !isFastCharging && batt1.hasBattery && avgWatts >= 1.2 && !prevMap.isEmpty {
                let totals = Self.computeAggregateMetrics(previous: prevMap, current: samples1)
                let features = PowerFeatureVector(
                    brightness: sysState.displayBrightness ?? 0.55,
                    totalCPUPercent: totals.cpuPercent,
                    totalWakeupsPerSec: totals.wakeupsPerSec,
                    totalDiskMBPerSec: totals.diskMBPerSec,
                    bluetoothOn: sysState.bluetoothPowered ?? false,
                    wifiOn: sysState.wifiPowered ?? true,
                    lowPowerMode: sysState.lowPowerModeEnabled,
                    usbAllocatedWatts: usbSnap.totalAllocatedWatts
                )
                model.observe(features: features, actualWatts: avgWatts, weightMultiplier: stateWeight)
                didObserveModel = true
            }

            let params = model.currentParameters()
            let scored: [AppEnergyItem]
            if batt1.isOnBattery {
                let sleepPIDs = scanner.captureSleepAssertionPIDs()
                let floorOverride: Double? = params.sampleCount >= 15
                    ? params.estimatedHardwareFloorWatts(
                        brightness: sysState.displayBrightness,
                        bluetoothOn: sysState.bluetoothPowered,
                        wifiOn: sysState.wifiPowered
                    )
                    : nil
                scored = scorer.computeItems(
                    previousSamples: prevMap,
                    currentSamples: samples1,
                    runningApps: runningApps,
                    sleepAssertionPIDs: sleepPIDs,
                    battery: batt1,
                    learnedParams: params,
                    hardwareFloorOverride: floorOverride,
                    frozenIDs: currentFrozen
                )
            } else {
                scored = []
            }

            return (batt1, usbSnap, samples1, scored, sysState, params, didObserveModel, netSnap, netAlerts)
        }.value

        let prevBatt = previousBatterySnapshot
        self.battery = result.0
        self.usbPower = result.1
        self.previousBatterySnapshot = result.0
        self.previousSamples = Dictionary(uniqueKeysWithValues: result.2.map { ($0.pid, $0) })
        if !result.3.isEmpty {
            self.items = result.3
        }
        self.lastSystemState = result.4
        self.learnedParams = result.5
        if result.6 {
            self.lastCalibrationUpdateDate = Date()
            self.lastModelObservationDate = Date()
        }
        if let netSnap = result.7 {
            self.networkSnapshot = netSnap
        }
        if outboundAlertsEnabled {
            for alert in result.8 {
                notifications.postOutboundFlowAlert(alert)
            }
        }

        if result.0.systemWatts > 0.1 {
            recordSparklinePoint(watts: result.0.systemWatts, markedClean: false)
        }

        evaluateAutoPilotAndVampires(previousBattery: prevBatt, currentBattery: result.0, scoredItems: result.3)
    }

    private func startActivePolling() {
        activePollingTask?.cancel()
        activePollingTask = Task { [weak self] in
            guard let self else { return }
            let needsWarmup = self.previousSamples.isEmpty
            await self.performScanCycle(allowModelLearning: !needsWarmup)

            if needsWarmup && !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(650))
                if !Task.isCancelled && self.isPopoverVisible {
                    await self.performScanCycle(allowModelLearning: true)
                }
            }

            while !Task.isCancelled && self.isPopoverVisible {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled && self.isPopoverVisible else { break }
                await self.performScanCycle(allowModelLearning: true)
            }
        }
    }

    private func performScanCycle(allowModelLearning: Bool) async {
        isRefreshing = true
        defer { isRefreshing = false }

        let runningApps = processScanner.captureRunningApps()
        let prev = previousSamples
        let currentFrozen = frozenIDs
        let currentTrustedNet = trustedNetworkIDs
        let batterySvc = batteryService
        let usbSvc = usbService
        let scanner = processScanner
        let netScanner = networkScanner
        let netDetector = outboundDetector
        let scorer = scorer
        let adviceSvc = adviceService
        let model = adaptiveModel
        let scanNet = (selectedTab == .network) || outboundAlertsEnabled

        let now = Date()
        let shouldObserveNow = allowModelLearning && now.timeIntervalSince(lastModelObservationDate) >= 30.0
        if shouldObserveNow {
            lastModelObservationDate = now
        }

        let result = await Task.detached(priority: .utility) { () -> (BatterySnapshot, USBPowerSnapshot, [RawProcessSample], [AppEnergyItem], [PowerAdviceItem], SystemPowerState, PowerFeatureVector?, LearnedPowerParameters, Bool, NetworkFlowSnapshot?, [OutboundFlowAlert]) in
            let batterySnap = batterySvc.readSnapshot()
            let usbSnap = usbSvc.readSnapshot()
            let samples = scanner.captureUserProcessSamples()
            let sleepPIDs = scanner.captureSleepAssertionPIDs()
            let sysState = adviceSvc.readSystemState()

            var netSnap: NetworkFlowSnapshot? = nil
            var netAlerts: [OutboundFlowAlert] = []
            if scanNet {
                let netSamples = netScanner.captureNetworkSamples()
                let analysis = netDetector.analyze(
                    networkSamples: netSamples,
                    processSamples: samples,
                    runningApps: runningApps,
                    trustedIDs: currentTrustedNet,
                    frozenIDs: currentFrozen
                )
                netSnap = analysis.snapshot
                netAlerts = analysis.alerts
            }

            var featureVec: PowerFeatureVector? = nil
            var didObserveModel = false
            if let prevTimestamp = prev.values.first?.timestamp,
               let currTimestamp = samples.first?.timestamp {
                let dt = currTimestamp.timeIntervalSince(prevTimestamp)
                // Only observe on tightly aligned short windows (<= 6s) and skip fast charging.
                if dt >= 0.4 && dt <= 6.0 {
                    let totals = Self.computeAggregateMetrics(previous: prev, current: samples)
                    let vec = PowerFeatureVector(
                        brightness: sysState.displayBrightness ?? 0.55,
                        totalCPUPercent: totals.cpuPercent,
                        totalWakeupsPerSec: totals.wakeupsPerSec,
                        totalDiskMBPerSec: totals.diskMBPerSec,
                        bluetoothOn: sysState.bluetoothPowered ?? false,
                        wifiOn: sysState.wifiPowered ?? true,
                        lowPowerMode: sysState.lowPowerModeEnabled,
                        usbAllocatedWatts: usbSnap.totalAllocatedWatts
                    )
                    featureVec = vec
                    let isFastCharging = (batterySnap.state == .charging && batterySnap.batteryFlowWatts > 4.0)
                    let stateWeight = batterySnap.isOnBattery ? 1.0 : 0.45
                    if shouldObserveNow && !isFastCharging && batterySnap.hasBattery && batterySnap.systemWatts >= 1.2 {
                        model.observe(features: vec, actualWatts: batterySnap.systemWatts, weightMultiplier: stateWeight)
                        didObserveModel = true
                    }
                }
            }

            let params = model.currentParameters()
            let floorOverride: Double? = params.sampleCount >= 15
                ? params.estimatedHardwareFloorWatts(
                    brightness: sysState.displayBrightness,
                    bluetoothOn: sysState.bluetoothPowered,
                    wifiOn: sysState.wifiPowered
                )
                : nil

            let scored = scorer.computeItems(
                previousSamples: prev,
                currentSamples: samples,
                runningApps: runningApps,
                sleepAssertionPIDs: sleepPIDs,
                battery: batterySnap,
                learnedParams: params,
                hardwareFloorOverride: floorOverride,
                frozenIDs: currentFrozen
            )

            let advice = SystemAdviceService.buildAdvice(
                state: sysState,
                battery: batterySnap,
                items: scored,
                hasSavedPreviousBrightness: adviceSvc.hasSavedBrightness(),
                learnedParams: params,
                usbPower: usbSnap
            )
            return (batterySnap, usbSnap, samples, scored, advice, sysState, featureVec, params, didObserveModel, netSnap, netAlerts)
        }.value

        let prevBatt = previousBatterySnapshot
        self.battery = result.0
        self.usbPower = result.1
        self.previousBatterySnapshot = result.0
        self.previousSamples = Dictionary(uniqueKeysWithValues: result.2.map { ($0.pid, $0) })
        self.items = result.3
        self.adviceItems = result.4
        self.lastSystemState = result.5
        if let fv = result.6 {
            self.lastFeatureVector = fv
        }
        self.learnedParams = result.7
        if result.8 {
            self.lastCalibrationUpdateDate = Date()
        }
        if let netSnap = result.9 {
            self.networkSnapshot = netSnap
        }
        if outboundAlertsEnabled {
            for alert in result.10 {
                notifications.postOutboundFlowAlert(alert)
            }
        }

        if result.0.systemWatts > 0.1 {
            recordSparklinePoint(watts: result.0.systemWatts, markedClean: false)
        }

        let activeIDs = Set(result.3.map(\.id))
        uncheckedIDs = uncheckedIDs.intersection(activeIDs)
        frozenIDs = frozenIDs.intersection(activeIDs)

        evaluateAutoPilotAndVampires(previousBattery: prevBatt, currentBattery: result.0, scoredItems: result.3)
    }

    private func evaluateAutoPilotAndVampires(
        previousBattery: BatterySnapshot?,
        currentBattery: BatterySnapshot,
        scoredItems: [AppEnergyItem]
    ) {
        if let decision = autoPilotEvaluator.evaluate(
            previous: previousBattery,
            current: currentBattery,
            autoLowBatteryEnabled: autoPilotLowBatteryEnabled,
            autoPlugInPerfEnabled: autoPilotPlugInPerfEnabled,
            activePreset: activePreset
        ) {
            switch decision {
            case .switchToMaxBattery:
                selectPreset(.maxBattery, triggeredByAutoPilot: true)
                notifications.postAutoPilotNotice(
                    title: "Auto-Pilot : Mode Autonomie",
                    body: "Batterie à \(currentBattery.percentage)% — écran et radios optimisés automatiquement."
                )
            case .switchToMaxPerformance:
                selectPreset(.maxPerformance, triggeredByAutoPilot: true)
                notifications.postAutoPilotNotice(
                    title: "Auto-Pilot : Mode Perf max",
                    body: "Chargeur branché — tes réglages d’écran et radios ont été restaurés."
                )
            }
        }

        if vampireAlertsEnabled && !scoredItems.isEmpty {
            let alerts = vampireDetector.evaluate(
                items: scoredItems,
                battery: currentBattery,
                pinnedIDs: pinnedIDs,
                frozenIDs: frozenIDs
            )
            for alert in alerts {
                notifications.postVampireAlert(alert)
            }
        }
    }

    private func recordSparklinePoint(watts: Double, markedClean: Bool) {
        let now = Date()
        if !markedClean, let last = wattHistory.last, now.timeIntervalSince(last.timestamp) < 10.0 {
            return
        }
        wattHistory.append(WattHistoryPoint(timestamp: now, watts: watts, markedClean: markedClean))
        if wattHistory.count > 45 {
            wattHistory.removeFirst(wattHistory.count - 45)
        }
    }

    private func scheduleCausalAppDelta(appID: String, predictedCPUWatts: Double, wattsBefore: Double) {
        let battSvc = batteryService
        let model = adaptiveModel
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            let wattsAfter = await Task.detached(priority: .utility) {
                battSvc.readSnapshot().systemWatts
            }.value
            await Task.detached(priority: .utility) {
                model.recordCausalSingleAppQuit(
                    appID: appID,
                    predictedCPUWatts: predictedCPUWatts,
                    wattsBefore: wattsBefore,
                    wattsAfter: wattsAfter
                )
            }.value
            await MainActor.run {
                self?.learnedParams = model.currentParameters()
            }
        }
    }

    private nonisolated static func computeAggregateMetrics(
        previous: [Int32: RawProcessSample],
        current: [RawProcessSample]
    ) -> (cpuPercent: Double, wakeupsPerSec: Double, diskMBPerSec: Double) {
        var totalCPU = 0.0
        var totalWakeups = 0.0
        var totalDiskBytes = 0.0

        for sample in current {
            guard let prev = previous[sample.pid] else { continue }
            let dt = sample.timestamp.timeIntervalSince(prev.timestamp)
            guard dt >= 0.2 else { continue }

            let dCpu = sample.cpuTimeNs >= prev.cpuTimeNs ? (sample.cpuTimeNs - prev.cpuTimeNs) : 0
            let dWk = sample.idleWakeups >= prev.idleWakeups ? (sample.idleWakeups - prev.idleWakeups) : 0
            let dDisk = sample.diskIOBytes >= prev.diskIOBytes ? (sample.diskIOBytes - prev.diskIOBytes) : 0

            totalCPU += min((Double(dCpu) / (dt * 1_000_000_000.0)) * 100.0, 1600.0)
            totalWakeups += Double(dWk) / dt
            totalDiskBytes += Double(dDisk) / dt
        }

        return (totalCPU, totalWakeups, totalDiskBytes / (1024.0 * 1024.0))
    }

    private func runClean(targets: [AppEnergyItem], mode: TerminationMode) {
        Haptics.success()
        recordSparklinePoint(watts: battery.systemWatts, markedClean: true)
        let result = cleaner.clean(
            items: targets,
            pinnedIDs: pinnedIDs,
            mode: mode,
            currentWatts: battery.systemWatts
        )
        frozenIDs = cleaner.frozenItemIDs
        showCleanBanner(result)

        let closedSet = Set(result.closedNames)
        items.removeAll { closedSet.contains($0.displayName) }
        schedulePostCleanRefresh()
    }

    private func showCleanBanner(_ result: CleanResult) {
        bannerDismissTask?.cancel()
        lastCleanResult = result
        bannerDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, let self else { return }
            self.lastCleanResult = nil
        }
    }

    private func showAdviceFeedback(_ message: String) {
        adviceBannerDismissTask?.cancel()
        adviceFeedback = message
        adviceBannerDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, let self else { return }
            self.adviceFeedback = nil
        }
    }

    private func schedulePostCleanRefresh() {
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(900))
            guard let self, self.isPopoverVisible else { return }
            await self.performScanCycle(allowModelLearning: false)
        }
    }
}
