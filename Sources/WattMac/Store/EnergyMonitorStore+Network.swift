import AppKit
import Foundation
import WattMacCore

extension EnergyMonitorStore {
    // MARK: - Network Flow Actions & On-Demand Remote Connection Inspector

    func toggleInspectNetworkItem(_ item: AppNetworkFlowItem) {
        if expandedNetworkItemID == item.id {
            expandedNetworkItemID = nil
            return
        }

        expandedNetworkItemID = item.id
        isLoadingEndpoints = true
        let scanner = networkScanner
        let intel = endpointIntelligence
        let pids = item.allPIDs
        let itemID = item.id
        let appName = item.displayName
        let bundleID = item.bundleIdentifier
        let kind = item.kind

        Task { [weak self] in
            let endpoints = await Task.detached(priority: .userInitiated) {
                let raw = scanner.captureRemoteEndpoints(forPIDs: pids)
                return intel.enrich(endpoints: raw, appName: appName, bundleIdentifier: bundleID, kind: kind)
            }.value
            guard let self, self.expandedNetworkItemID == itemID else { return }
            self.inspectedEndpointsByID[itemID] = endpoints
            self.isLoadingEndpoints = false
        }
    }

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
        expandedNetworkItemID = nil
        inspectedEndpointsByID.removeAll()
        refreshNow()
    }

    func copyEndpointAddress(_ endpoint: NetworkEndpoint) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(endpoint.displayAddress, forType: .string)
        Haptics.tick()
        showAdviceFeedback("Copié : \(endpoint.displayAddress)")
    }

    func icon(forNetworkItem item: AppNetworkFlowItem) -> NSImage? {
        cachedIcon(id: item.id, kind: item.kind, bundleIdentifier: item.bundleIdentifier, primaryPID: item.primaryPID, bundlePath: item.bundlePath)
    }
}
