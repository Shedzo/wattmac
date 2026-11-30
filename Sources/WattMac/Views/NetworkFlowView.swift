import AppKit
import SwiftUI
import WattMacCore

struct NetworkFlowView: View {
    let snapshot: NetworkFlowSnapshot
    let searchQuery: String
    let frozenIDs: Set<String>
    let iconProvider: (AppNetworkFlowItem) -> NSImage?
    let onToggleFreeze: (AppNetworkFlowItem) -> Void
    let onToggleTrust: (AppNetworkFlowItem) -> Void
    let onQuit: (AppNetworkFlowItem, TerminationMode) -> Void

    private var filteredItems: [AppNetworkFlowItem] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return snapshot.items }
        return snapshot.items.filter {
            $0.displayName.localizedCaseInsensitiveContains(q)
                || ($0.bundleIdentifier?.localizedCaseInsensitiveContains(q) ?? false)
        }
    }

    var body: some View {
        VStack(spacing: 8) {
            // Compact live throughput summary bar
            throughputCard

            if filteredItems.isEmpty {
                emptyView
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(filteredItems) { item in
                            NetworkFlowRowView(
                                item: item,
                                icon: iconProvider(item),
                                isFrozen: frozenIDs.contains(item.id),
                                onToggleFreeze: { onToggleFreeze(item) },
                                onToggleTrust: { onToggleTrust(item) },
                                onQuit: { mode in onQuit(item, mode) }
                            )
                        }
                    }
                    .padding(.vertical, 2)
                    .padding(.trailing, 12)
                }
                .scrollIndicators(.automatic)
            }
        }
    }

    private var throughputCard: some View {
        HStack(spacing: 10) {
            // Outbound (primary focus)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 10.5))
                        .foregroundStyle(snapshot.alertCount > 0 ? .red : .orange)
                    Text("SORTANT")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .tracking(0.4)
                }
                Text(AppNetworkFlowItem.formatRate(snapshot.totalOutPerSec))
                    .font(.system(size: 14, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                Text("Session \(AppNetworkFlowItem.formatBytes(snapshot.totalSessionOut))")
                    .font(.system(size: 9.5))
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
            }

            Divider()
                .frame(height: 36)

            // Inbound
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.blue)
                    Text("ENTRANT")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .tracking(0.4)
                }
                Text(AppNetworkFlowItem.formatRate(snapshot.totalInPerSec))
                    .font(.system(size: 14, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                Text("Session \(AppNetworkFlowItem.formatBytes(snapshot.totalSessionIn))")
                    .font(.system(size: 9.5))
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
            }

            Spacer(minLength: 4)

            // Anomaly health pill
            statusBadge
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    snapshot.alertCount > 0 ? Color.red.opacity(0.35) : Color.primary.opacity(0.06),
                    lineWidth: 1
                )
        )
    }

    private var statusBadge: some View {
        let (text, icon, color): (String, String, Color) = if snapshot.alertCount > 0 {
            ("\(snapshot.alertCount) alerte\(snapshot.alertCount > 1 ? "s" : "")", "exclamationmark.triangle.fill", .red)
        } else if snapshot.watchCount > 0 {
            ("\(snapshot.watchCount) actif\(snapshot.watchCount > 1 ? "s" : "")", "eye.fill", .orange)
        } else {
            ("Normal", "checkmark.shield.fill", .green)
        }

        return HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .semibold))
            Text(text)
                .font(.system(size: 10, weight: .semibold))
        }
        .foregroundStyle(color)
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .background(color.opacity(0.13), in: Capsule())
    }

    private var emptyView: some View {
        VStack(spacing: 7) {
            Image(systemName: "network")
                .font(.system(size: 22))
                .foregroundStyle(.secondary)
            Text("Analyse des flux réseau…")
                .font(.system(size: 12.5, weight: .semibold))
            Text("Les débits sortants (↑) et entrants (↓) par application apparaissent dès le premier relevé.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 26)
        }
    }
}

private struct NetworkFlowRowView: View {
    let item: AppNetworkFlowItem
    let icon: NSImage?
    let isFrozen: Bool
    let onToggleFreeze: () -> Void
    let onToggleTrust: () -> Void
    let onQuit: (TerminationMode) -> Void

    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 9) {
            iconView
                .frame(width: 24, height: 24)
                .opacity(isFrozen ? 0.5 : 1.0)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(item.displayName)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if isFrozen {
                        badge("Gelée", color: .cyan)
                    } else if item.anomalyLevel == .alert {
                        badge("Anormal", color: .red)
                    } else if item.anomalyLevel == .watch {
                        badge("Surveillé", color: .orange)
                    } else if item.isTrusted {
                        badge("Approuvé", color: .blue)
                    }

                    if item.processCount > 1 {
                        Text("\(item.processCount)")
                            .font(.system(size: 9, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(.primary.opacity(0.07), in: Capsule())
                    }
                }

                if let reason = item.anomalyReason, !isFrozen {
                    Text(reason)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(item.anomalyLevel == .alert ? .red : .orange)
                        .lineLimit(1)
                } else {
                    Text("Session : ↑ \(item.formattedSessionOut) · ↓ \(item.formattedSessionIn)")
                        .font(.system(size: 10))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            if isHovering && !item.isProtected {
                HStack(spacing: 4) {
                    Button(action: onToggleFreeze) {
                        Image(systemName: isFrozen ? "play.fill" : "snowflake")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.cyan)
                            .frame(width: 23, height: 23)
                            .background(.cyan.opacity(0.13), in: RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                    .help(isFrozen ? "Reprendre" : "Geler (coupe instantanément l’envoi sans fermer)")

                    Button(action: onToggleTrust) {
                        Image(systemName: item.isTrusted ? "checkmark.shield.fill" : "checkmark.shield")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(item.isTrusted ? .blue : .secondary)
                            .frame(width: 23, height: 23)
                            .background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                    .help(item.isTrusted ? "Retirer des apps réseau approuvées" : "Approuver (ignorer les alertes d’envoi)")

                    Button {
                        let force = NSEvent.modifierFlags.contains(.option)
                        onQuit(force ? .force : .graceful)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.red)
                            .frame(width: 23, height: 23)
                            .background(.red.opacity(0.13), in: RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                    .help("Fermer (⌥ + clic pour forcer)")
                }
            } else {
                VStack(alignment: .trailing, spacing: 2) {
                    Text("↑ \(item.formattedOutRate)")
                        .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                        .foregroundStyle(outboundColor)
                    Text("↓ \(item.formattedInRate)")
                        .font(.system(size: 9.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                }
                .frame(minWidth: 66, alignment: .trailing)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6.5)
        .background(
            RoundedRectangle(cornerRadius: WattTheme.rowRadius, style: .continuous)
                .fill(rowBackground)
        )
        .contentShape(Rectangle())
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.12)) {
                isHovering = hovering
            }
        }
        .contextMenu {
            if !item.isProtected {
                Button(isFrozen ? "Reprendre" : "Geler (stopper l’envoi)") {
                    onToggleFreeze()
                }
                Button(item.isTrusted ? "Retirer des apps approuvées" : "Approuver cet envoi") {
                    onToggleTrust()
                }
                Divider()
                Button("Fermer proprement") {
                    onQuit(.graceful)
                }
                Button("Forcer à quitter", role: .destructive) {
                    onQuit(.force)
                }
            }
        }
    }

    private var outboundColor: Color {
        if item.anomalyLevel == .alert { return .red }
        if item.anomalyLevel == .watch || item.bytesOutPerSec >= 100 * 1024 { return .orange }
        return item.bytesOutPerSec >= 1024 ? .primary : .secondary
    }

    private var rowBackground: Color {
        if item.anomalyLevel == .alert { return Color.red.opacity(isHovering ? 0.12 : 0.07) }
        if isFrozen { return Color.cyan.opacity(0.05) }
        return isHovering ? Color.primary.opacity(0.055) : Color.clear
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 8.5, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 4.5)
            .padding(.vertical, 1)
            .background(color.opacity(0.14), in: Capsule())
    }

    @ViewBuilder
    private var iconView: some View {
        if let icon {
            Image(nsImage: icon)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.primary.opacity(0.07))
                Image(systemName: item.kind == .application ? "app.fill" : "network")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
            }
        }
    }
}
