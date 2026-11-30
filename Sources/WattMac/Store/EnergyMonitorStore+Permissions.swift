import Foundation

extension EnergyMonitorStore {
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

    func toggleLaunchAtLogin() {
        launchAtLoginEnabled = LoginItemManager.setEnabled(!launchAtLoginEnabled)
    }
}
