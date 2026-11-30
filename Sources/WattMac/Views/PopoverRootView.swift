import AppKit
import SwiftUI
import WattMacCore

struct PopoverRootView: View {
    @Bindable var store: EnergyMonitorStore
    @FocusState private var isSearchFieldFocused: Bool

    var body: some View {
        Group {
            if store.showPermissionsSheet, let permSnap = store.permissionsSnapshot {
                PermissionsCheckView(
                    snapshot: permSnap,
                    onRefresh: {
                        Task { await store.refreshPermissions(autoPresentIfNeeded: false) }
                    },
                    onCopyCommand: { store.copyQuarantineCommand() },
                    onOpenTerminal: { store.permissionsService.openTerminalApp() },
                    onRequestNotifications: { store.requestNotificationsPermission() },
                    onOpenNotificationsSettings: { store.permissionsService.openNotificationsSettings() },
                    onRequestBluetooth: { store.requestBluetoothPermission() },
                    onOpenBluetoothSettings: { store.permissionsService.openBluetoothSettings() },
                    onRequestAutomation: { store.requestAutomationPermission() },
                    onOpenAutomationSettings: { store.permissionsService.openAutomationSettings() },
                    onToggleLaunchAtLogin: { store.toggleLaunchAtLogin() },
                    onContinue: { store.dismissPermissionsSheet() }
                )
            } else if store.showBatteryHistory {
                BatteryHistory24hView(
                    summary: store.batteryHistory24h,
                    battery: store.battery,
                    isRefreshing: store.isRefreshingBatteryHistory,
                    onRefresh: { store.refreshBatteryHistory24h(reimportSystemLog: true) },
                    onBack: { store.closeBatteryHistory() }
                )
            } else {
                mainContentView
            }
        }
        .onAppear {
            store.popoverDidOpen()
            Task { await store.refreshPermissions(autoPresentIfNeeded: false) }
        }
        .onDisappear {
            store.popoverDidClose()
        }
    }

    private var mainContentView: some View {
        VStack(spacing: 10) {
            BatteryHeaderView(
                battery: store.battery,
                displayWatts: store.displayedSystemWatts,
                history24h: store.batteryHistory24h,
                learnedParams: store.learnedParams,
                lastCalibrationUpdate: store.lastCalibrationUpdateDate,
                hasMissingPermissions: store.permissionsSnapshot?.hasMissingRequiredSetup ?? false,
                wattHistory: store.wattHistory,
                appsWatts: store.smoothedAppsWatts,
                backgroundWatts: store.smoothedBackgroundWatts,
                usbWatts: store.smoothedUSBWatts,
                usbDevices: store.usbPower.devices,
                baselineWatts: store.smoothedBaselineWatts,
                frozenCount: store.frozenIDs.count,
                isRefreshing: store.isManualRefreshing,
                showWattsInMenuBar: store.showWattsInMenuBar,
                vampireAlertsEnabled: store.vampireAlertsEnabled,
                outboundAlertsEnabled: store.outboundAlertsEnabled,
                autoLowBatteryEnabled: store.autoPilotLowBatteryEnabled,
                autoPlugInPerfEnabled: store.autoPilotPlugInPerfEnabled,
                launchAtLoginEnabled: store.launchAtLoginEnabled,
                onRefresh: { store.refreshNow(userInitiated: true) },
                onToggleMenuBarWatts: { store.showWattsInMenuBar.toggle() },
                onToggleVampireAlerts: { store.vampireAlertsEnabled.toggle() },
                onToggleOutboundAlerts: { store.outboundAlertsEnabled.toggle() },
                onToggleAutoLowBattery: { store.autoPilotLowBatteryEnabled.toggle() },
                onToggleAutoPlugInPerf: { store.autoPilotPlugInPerfEnabled.toggle() },
                onToggleLaunchAtLogin: { store.toggleLaunchAtLogin() },
                onOpenPermissions: { store.openPermissionsSheet() },
                onOpenHistory: { store.openBatteryHistory() },
                onResumeAllFrozen: { store.resumeAllFrozen() },
                onResetCalibration: { store.resetCalibration() },
                onQuitApp: { NSApplication.shared.terminate(nil) }
            )

            // 3 quick session presets right under the header
            SessionPresetBarView(
                activePreset: store.activePreset,
                applyingPreset: store.applyingPreset,
                maxBatterySavingsWatts: store.maxBatteryPresetSavingsWatts,
                balancedSavingsWatts: store.balancedPresetSavingsWatts,
                activeReport: store.activePresetReport,
                cleanableAllCount: store.allCleanableItems.count,
                cleanableAllWatts: store.allCleanableWatts,
                cleanableBgCount: store.cleanableBackgroundItems.count,
                cleanableBgWatts: store.cleanableBackgroundWatts,
                onSelectPreset: { preset in store.selectPreset(preset) },
                onToggleLowPower: { enable in store.toggleLowPowerFromPreset(enable) },
                onCleanBackground: { store.cleanBackgroundFromPreset() },
                onCleanAll: { store.cleanAllFromPreset() },
                onDismissFollowUp: { store.dismissPresetReport() }
            )

            // Sleek pill tab bar (never truncates badges) + on-demand search bar (⌘F)
            VStack(spacing: 6) {
                pillTabBar

                if store.selectedTab != .advice {
                    if store.isSearchVisible {
                        HStack(spacing: 6) {
                            HStack(spacing: 5) {
                                Image(systemName: "magnifyingglass")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.tertiary)
                                TextField("Filtrer une app ou un process…", text: $store.searchQuery)
                                    .textFieldStyle(.plain)
                                    .font(.system(size: 11.5))
                                    .focused($isSearchFieldFocused)
                                Button {
                                    withAnimation(.easeInOut(duration: 0.15)) {
                                        store.searchQuery = ""
                                        store.isSearchVisible = false
                                    }
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(.tertiary)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4.5)
                            .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        }
                        .transition(.opacity.combined(with: .move(edge: .top)))
                    } else if store.selectedTab != .network {
                        // Ultra-slim utility micro-row (saves ~22 pt of visual clutter)
                        HStack(spacing: 7) {
                            if !store.frozenIDs.isEmpty {
                                Button {
                                    store.resumeAllFrozen()
                                } label: {
                                    HStack(spacing: 3.5) {
                                        Image(systemName: "snowflake")
                                            .font(.system(size: 9.5, weight: .semibold))
                                        Text("\(store.frozenIDs.count) gelée\(store.frozenIDs.count > 1 ? "s" : "") · Reprendre")
                                            .font(.system(size: 10, weight: .semibold))
                                    }
                                    .foregroundStyle(.cyan)
                                    .padding(.horizontal, 6.5)
                                    .padding(.vertical, 2)
                                    .background(.cyan.opacity(0.13), in: Capsule())
                                }
                                .buttonStyle(.plain)
                            } else {
                                Text("Trié par impact")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.tertiary)
                            }

                            Spacer()

                            Button {
                                withAnimation(.easeInOut(duration: 0.15)) {
                                    store.isSearchVisible = true
                                    isSearchFieldFocused = true
                                }
                            } label: {
                                Image(systemName: "magnifyingglass")
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .keyboardShortcut("f", modifiers: .command)
                            .help("Filtrer (⌘F)")

                            Text("·")
                                .foregroundStyle(.quaternary)

                            Button("Tout") {
                                store.selectAllCleanableInCurrentTab()
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .disabled(store.cleanableItemsInCurrentTab.isEmpty)

                            Text("·")
                                .foregroundStyle(.quaternary)

                            Button("Aucun") {
                                store.deselectAllInCurrentTab()
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .disabled(store.selectedForCleanItems.isEmpty)
                        }
                        .padding(.horizontal, 2)
                    }
                }
            }

            // Content area
            if store.selectedTab == .advice {
                AdviceListView(
                    recommended: store.recommendedAdvice,
                    optional: store.optionalAdvice,
                    optimized: store.optimizedAdvice,
                    applyingIDs: store.applyingAdviceIDs,
                    onApply: { item in store.applyAdvice(item) },
                    onUndo: { item in store.undoAdvice(item) }
                )
            } else if store.selectedTab == .network {
                NetworkFlowView(
                    snapshot: store.networkSnapshot,
                    searchQuery: store.searchQuery,
                    frozenIDs: store.frozenIDs,
                    expandedItemID: store.expandedNetworkItemID,
                    endpointsByID: store.inspectedEndpointsByID,
                    browserTabsByID: store.browserTabsByID,
                    isLoadingEndpoints: store.isLoadingEndpoints,
                    iconProvider: { item in store.icon(forNetworkItem: item) },
                    onToggleInspect: { item in store.toggleInspectNetworkItem(item) },
                    onAuthorizeBrowserTabs: { item in store.authorizeAndInspectBrowserTabs(for: item) },
                    onOpenAutomationSettings: { store.openAutomationPrivacySettings() },
                    onCopyEndpoint: { ep in store.copyEndpointAddress(ep) },
                    onToggleFreeze: { item in store.toggleFreezeNetworkItem(item) },
                    onToggleTrust: { item in store.toggleTrustNetworkItem(item) },
                    onQuit: { item, mode in store.quitNetworkItem(item, mode: mode) }
                )
            } else if store.visibleItems.isEmpty {
                emptyStateView
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(store.visibleItems) { item in
                            ProcessRowView(
                                item: item,
                                displayWatts: store.displayedWatts(for: item),
                                icon: store.icon(for: item),
                                showKindBadge: store.selectedTab == .all,
                                percentPerMinute: store.percentPerMinute(for: item),
                                gainMinutes: store.gainMinutes(for: item),
                                isChecked: store.isCheckedForClean(item),
                                isPinned: store.isPinned(item),
                                isFrozen: store.isFrozen(item),
                                onToggleCheck: { store.toggleChecked(item) },
                                onTogglePin: { store.togglePin(item) },
                                onToggleFreeze: { store.toggleFreeze(item) },
                                onQuit: { mode in store.quitSingle(item, mode: mode) }
                            )
                        }
                    }
                    .padding(.vertical, 2)
                    .padding(.trailing, 12)
                }
                .scrollIndicators(.automatic)
            }

            Divider()

            if store.selectedTab == .advice {
                adviceFooterView
            } else if store.selectedTab == .network {
                networkFooterView
            } else {
                VStack(spacing: 6) {
                    if let feedback = store.adviceFeedback {
                        feedbackPill(feedback) {
                            store.dismissAdviceFeedback()
                        }
                    }
                    CleanFooterView(
                        currentWatts: store.battery.systemWatts,
                        projectedWatts: store.selectedProjectedWatts,
                        selectedCount: store.selectedForCleanItems.count,
                        totalCleanableCount: store.cleanableItemsInCurrentTab.count,
                        selectedWatts: store.selectedEstimatedWatts,
                        selectedPercent: store.selectedPercentOfTotal,
                        selectedPercentPerMinute: store.selectedPercentPerMinute,
                        gainMinutes: store.selectedGainMinutes,
                        lastCleanResult: store.lastCleanResult,
                        onCleanSelected: { mode in store.cleanSelected(mode: mode) },
                        onCleanAll: { mode in store.cleanAllUnpinned(mode: mode) },
                        onDismissBanner: { store.dismissBanner() }
                    )
                }
            }
        }
        .padding(13)
        .frame(width: WattTheme.popoverWidth, height: WattTheme.popoverHeight)
    }

    private var pillTabBar: some View {
        HStack(spacing: 3) {
            tabPill(.all, title: "Tout", badgeCount: 0, badgeColor: .clear)
            tabPill(.application, title: "Apps", badgeCount: 0, badgeColor: .clear)
            tabPill(.background, title: "Fond", badgeCount: 0, badgeColor: .clear)
            tabPill(
                .network,
                title: "Flux",
                badgeCount: store.networkSnapshot.alertCount,
                badgeColor: .red
            )
            tabPill(
                .advice,
                title: "Conseils",
                badgeCount: store.recommendedAdviceCount,
                badgeColor: .orange
            )
        }
        .padding(3)
        .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    private func tabPill(_ tab: ProcessFilterTab, title: String, badgeCount: Int, badgeColor: Color) -> some View {
        let isSelected = store.selectedTab == tab
        return Button {
            withAnimation(.easeInOut(duration: 0.14)) {
                store.selectedTab = tab
            }
            if tab == .network && store.networkSnapshot.items.isEmpty {
                store.refreshNow()
            }
        } label: {
            HStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? .primary : .secondary)
                    .lineLimit(1)

                if badgeCount > 0 {
                    Text("\(badgeCount)")
                        .font(.system(size: 9, weight: .bold))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                        .padding(.horizontal, 4.5)
                        .padding(.vertical, 1)
                        .background(badgeColor, in: Capsule())
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isSelected ? Color.primary.opacity(0.11) : Color.clear)
            )
        }
        .buttonStyle(.plain)
    }

    private var networkFooterView: some View {
        VStack(spacing: 6) {
            if let feedback = store.adviceFeedback {
                feedbackPill(feedback) {
                    store.dismissAdviceFeedback()
                }
            }

            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1.5) {
                    Text("\(store.networkSnapshot.items.count) flux suivis")
                        .font(.system(size: 11, weight: .semibold))
                    Text("Détection locale sans sudo (nettop)")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }

                Spacer(minLength: 4)

                Button("Réinit.") {
                    store.resetNetworkSession()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Remettre à zéro les compteurs de session réseau")

                if store.networkSnapshot.alertCount > 0 {
                    Button {
                        store.freezeAllAlertingNetworkItems()
                    } label: {
                        Label("Geler alertes (\(store.networkSnapshot.alertCount))", systemImage: "snowflake")
                            .font(.system(size: 11, weight: .semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                }
            }
        }
    }

    private func feedbackPill(_ text: String, onDismiss: @escaping () -> Void) -> some View {
        HStack(spacing: 7) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 11.5))
                .foregroundStyle(.green)
            Text(text)
                .font(.system(size: 10.5, weight: .medium))
                .lineLimit(1)
            Spacer()
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(.green.opacity(0.11), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var adviceFooterView: some View {
        VStack(spacing: 8) {
            if let feedback = store.adviceFeedback {
                feedbackPill(feedback) {
                    store.dismissAdviceFeedback()
                }
            }

            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    if !store.batchApplicableAdvice.isEmpty {
                        HStack(spacing: 4) {
                            Text("\(store.batchApplicableAdvice.count) action\(store.batchApplicableAdvice.count > 1 ? "s" : "") rapide\(store.batchApplicableAdvice.count > 1 ? "s" : "")")
                                .font(.system(size: 11, weight: .semibold))
                            if let mins = store.batchAdviceGainMinutes {
                                Text("(\(BatterySnapshot.formatGain(minutes: mins)))")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.green)
                            }
                        }
                        Text(String(format: "~%.1f W économisables sans mot de passe", store.batchAdviceWatts))
                            .font(.system(size: 10))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Conseils rapides")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                        Text("Aucune action automatique restante")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                    }
                }

                Spacer(minLength: 4)

                Button {
                    store.applyAllSafeAdvice()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "wand.and.stars")
                            .font(.system(size: 11, weight: .semibold))
                        Text("Optimiser (\(store.batchApplicableAdvice.count))")
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5)
                }
                .buttonStyle(.borderedProminent)
                .disabled(store.batchApplicableAdvice.isEmpty)
            }
        }
    }

    private var emptyStateView: some View {
        VStack(spacing: 8) {
            Image(systemName: store.searchQuery.isEmpty ? "leaf.fill" : "magnifyingglass")
                .font(.system(size: 24))
                .foregroundStyle(store.searchQuery.isEmpty ? .green.opacity(0.8) : .secondary)
            Text(store.searchQuery.isEmpty ? "Tout est calme" : "Aucun résultat")
                .font(.system(size: 13, weight: .semibold))
            Text(
                store.searchQuery.isEmpty
                    ? "Aucune application énergivore détectée dans cet onglet."
                    : "Essaie un autre terme de recherche."
            )
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 24)
        }
    }
}
