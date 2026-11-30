import Foundation
import WattMacCore

extension EnergyMonitorStore {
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

    func runClean(targets: [AppEnergyItem], mode: TerminationMode) {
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

    func dismissBanner() {
        bannerDismissTask?.cancel()
        lastCleanResult = nil
    }

    func dismissAdviceFeedback() {
        adviceBannerDismissTask?.cancel()
        adviceFeedback = nil
    }

    func showCleanBanner(_ result: CleanResult) {
        bannerDismissTask?.cancel()
        lastCleanResult = result
        bannerDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, let self else { return }
            self.lastCleanResult = nil
        }
    }

    func showAdviceFeedback(_ message: String) {
        adviceBannerDismissTask?.cancel()
        adviceFeedback = message
        adviceBannerDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, let self else { return }
            self.adviceFeedback = nil
        }
    }

    func schedulePostCleanRefresh() {
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(900))
            guard let self, self.isPopoverVisible else { return }
            await self.performScanCycle(allowModelLearning: false, forceNetworkScan: self.selectedTab == .network)
        }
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
                if kind == .displayBrightness || kind == .bluetooth || kind == .wifi {
                    self.scheduleCausalHardwareDelta(beforeFeatures: beforeFeatures, beforeWatts: beforeWatts)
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
        for item in targets { applyingAdviceIDs.insert(item.id) }

        let service = adviceService
        let kinds = targets.map(\.kind)
        let ids = targets.map(\.id)
        let beforeFeatures = lastFeatureVector
        let beforeWatts = battery.systemWatts

        Task {
            let appliedCount = await Task.detached(priority: .userInitiated) { () -> Int in
                kinds.reduce(0) { $0 + (service.apply($1) ? 1 : 0) }
            }.value

            for id in ids { self.applyingAdviceIDs.remove(id) }
            if appliedCount > 0 {
                self.showAdviceFeedback("\(appliedCount) conseil\(appliedCount > 1 ? "s" : "") appliqué\(appliedCount > 1 ? "s" : "")")
            }
            try? await Task.sleep(for: .milliseconds(450))
            await self.performScanCycle(allowModelLearning: false)
            if appliedCount > 0 {
                self.scheduleCausalHardwareDelta(beforeFeatures: beforeFeatures, beforeWatts: beforeWatts)
            }
        }
    }

    // MARK: - Session Presets

    func selectPreset(_ preset: SessionPreset, triggeredByAutoPilot: Bool = false) {
        if !triggeredByAutoPilot { Haptics.success() }
        applyingPreset = preset
        let service = adviceService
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
            if !report.appliedActions.isEmpty {
                self.scheduleCausalHardwareDelta(beforeFeatures: beforeFeatures, beforeWatts: beforeWatts)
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

    func resetCalibration() {
        adaptiveModel.reset()
        learnedParams = adaptiveModel.currentParameters()
        showAdviceFeedback("Calibration réinitialisée")
        refreshNow()
    }

    // MARK: - Causal ML Helpers

    func scheduleCausalAppDelta(appID: String, predictedCPUWatts: Double, wattsBefore: Double) {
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

    private func scheduleCausalHardwareDelta(beforeFeatures: PowerFeatureVector?, beforeWatts: Double) {
        guard let beforeFeatures, beforeWatts >= 1.5 else { return }
        let battSvc = batteryService
        let model = adaptiveModel
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.2))
            guard let self, let afterFeatures = self.lastFeatureVector else { return }
            let afterWatts = await Task.detached(priority: .utility) {
                battSvc.readSnapshot().systemWatts
            }.value
            guard afterWatts >= 1.0 else { return }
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
