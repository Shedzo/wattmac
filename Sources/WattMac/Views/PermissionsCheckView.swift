import SwiftUI

struct PermissionsCheckView: View {
    let snapshot: PermissionsSnapshot
    let onRefresh: () -> Void
    let onCopyCommand: () -> Void
    let onOpenTerminal: () -> Void
    let onRequestNotifications: () -> Void
    let onOpenNotificationsSettings: () -> Void
    let onRequestBluetooth: () -> Void
    let onOpenBluetoothSettings: () -> Void
    let onRequestAutomation: () -> Void
    let onOpenAutomationSettings: () -> Void
    let onToggleLaunchAtLogin: () -> Void
    let onContinue: () -> Void

    @State private var copiedCommand = false

    var body: some View {
        VStack(spacing: 12) {
            // Header
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill((snapshot.allCoreGranted ? Color.green : Color.blue).opacity(0.14))
                    Image(systemName: snapshot.allCoreGranted ? "checkmark.shield.fill" : "shield.lefthalf.filled")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(snapshot.allCoreGranted ? .green : .blue)
                }
                .frame(width: 34, height: 34)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Vérification & Autorisations")
                        .font(.system(size: 13.5, weight: .semibold))
                    Text("\(snapshot.grantedCount)/\(snapshot.totalCoreChecks) autorisations prêtes sur ce Mac")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button(action: onRefresh) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Revérifier les autorisations")
            }

            ScrollView {
                VStack(spacing: 8) {
                    // 1. Installation & Quarantine check
                    quarantineCard

                    // 2. Notifications
                    permissionRow(
                        title: "Notifications macOS",
                        subtitle: "Alertes « Vampire » (Geler/Fermer) et Auto-Pilot",
                        symbol: "bell.badge.fill",
                        state: snapshot.notificationsState,
                        actionLabel: snapshot.notificationsState == .denied ? "Réglages" : "Autoriser",
                        onAction: {
                            if snapshot.notificationsState == .denied {
                                onOpenNotificationsSettings()
                            } else {
                                onRequestNotifications()
                            }
                        }
                    )

                    // 3. Bluetooth
                    permissionRow(
                        title: "Accès Bluetooth",
                        subtitle: "Détecte les appareils connectés avant de couper le Bluetooth",
                        symbol: "wave.3.right",
                        state: snapshot.bluetoothState,
                        actionLabel: snapshot.bluetoothState == .denied ? "Réglages" : "Autoriser",
                        onAction: {
                            if snapshot.bluetoothState == .denied {
                                onOpenBluetoothSettings()
                            } else {
                                onRequestBluetooth()
                            }
                        }
                    )

                    // 4. Automation (System Events for Dark Mode)
                    permissionRow(
                        title: "Automatisation (Mode Sombre)",
                        subtitle: "Permet aux modes & conseils de basculer le mode sombre",
                        symbol: "moon.fill",
                        state: snapshot.automationState,
                        actionLabel: snapshot.automationState == .denied ? "Réglages" : "Autoriser",
                        onAction: {
                            if snapshot.automationState == .denied {
                                onOpenAutomationSettings()
                            } else {
                                onRequestAutomation()
                            }
                        }
                    )

                    // 5. Launch at Login (optional)
                    HStack(spacing: 10) {
                        statusIcon(symbol: "power.circle.fill", state: snapshot.launchAtLoginEnabled ? .granted : .optional)

                        VStack(alignment: .leading, spacing: 2) {
                            Text("Lancer au démarrage")
                                .font(.system(size: 12, weight: .semibold))
                            Text("Garde WattMac actif et la calibration continue en continu")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }

                        Spacer(minLength: 4)

                        Toggle("", isOn: Binding(
                            get: { snapshot.launchAtLoginEnabled },
                            set: { _ in onToggleLaunchAtLogin() }
                        ))
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                    }
                    .padding(10)
                    .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(.primary.opacity(0.06), lineWidth: 1)
                    )
                }
                .padding(.trailing, 10)
            }

            Divider()

            HStack {
                Text("Réouvrable dans le menu ⋯")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)

                Spacer()

                Button(action: onContinue) {
                    Text(snapshot.allCoreGranted ? "Ouvrir WattMac" : "Continuer")
                        .font(.system(size: 12, weight: .semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 5)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(14)
        .frame(width: WattTheme.popoverWidth, height: WattTheme.popoverHeight)
    }

    private var quarantineCard: some View {
        let isClean = !snapshot.isQuarantined && !snapshot.isTranslocated
        let locationWarning = !snapshot.isInstalledInApplications
        let state: PermissionState = isClean && !locationWarning ? .granted : (snapshot.isQuarantined || snapshot.isTranslocated ? .needsAction : .optional)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                statusIcon(symbol: "app.badge.checkmark", state: state)

                VStack(alignment: .leading, spacing: 2) {
                    Text(isClean ? "Quarantaine macOS levée" : "Quarantaine macOS détectée")
                        .font(.system(size: 12, weight: .semibold))

                    Text(quarantineSubtitle(isClean: isClean, locationWarning: locationWarning))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                Spacer(minLength: 4)

                if isClean && !locationWarning {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(.green)
                }
            }

            if !isClean || locationWarning {
                VStack(alignment: .leading, spacing: 6) {
                    Text(snapshot.quarantineCommand)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.primary.opacity(0.85))
                        .textSelection(.enabled)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous))

                    HStack(spacing: 7) {
                        Button {
                            onCopyCommand()
                            copiedCommand = true
                            Task {
                                try? await Task.sleep(for: .seconds(2))
                                copiedCommand = false
                            }
                        } label: {
                            Label(copiedCommand ? "Copiée !" : "Copier la commande", systemImage: copiedCommand ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 10.5, weight: .semibold))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button(action: onOpenTerminal) {
                            Label("Ouvrir Terminal", systemImage: "terminal")
                                .font(.system(size: 10.5, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Spacer()
                    }
                }
            }
        }
        .padding(10)
        .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(state == .needsAction ? Color.orange.opacity(0.35) : Color.primary.opacity(0.06), lineWidth: 1)
        )
    }

    private func quarantineSubtitle(isClean: Bool, locationWarning: Bool) -> String {
        if snapshot.isTranslocated {
            return "L’app tourne en mode isolé (App Translocation). Glisse-la dans /Applications puis lance la commande ci-dessous."
        }
        if snapshot.isQuarantined {
            return "Exécute cette commande une seule fois dans le Terminal pour débloquer toutes les fonctions macOS."
        }
        if locationWarning {
            return "Quarantaine levée ✓ · Conseil : glisse WattMac.app dans /Applications pour le lancement au démarrage."
        }
        return "Installée dans /Applications et prête à l’emploi"
    }

    private func permissionRow(
        title: String,
        subtitle: String,
        symbol: String,
        state: PermissionState,
        actionLabel: String,
        onAction: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 10) {
            statusIcon(symbol: symbol, state: state)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                Text(subtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Spacer(minLength: 4)

            if state == .granted {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(.green)
            } else {
                Button(action: onAction) {
                    Text(actionLabel)
                        .font(.system(size: 10.5, weight: .semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                }
                .buttonStyle(.bordered)
                .tint(state == .denied ? .orange : .blue)
                .controlSize(.small)
            }
        }
        .padding(10)
        .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(.primary.opacity(0.06), lineWidth: 1)
        )
    }

    private func statusIcon(symbol: String, state: PermissionState) -> some View {
        let color: Color = switch state {
        case .granted: .green
        case .needsAction: .blue
        case .denied: .orange
        case .optional: .secondary
        }
        return ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(color.opacity(0.13))
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(color)
        }
        .frame(width: 28, height: 28)
    }
}
