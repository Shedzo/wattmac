import AppKit
import SwiftUI
import WattMacCore

struct NetworkFlowView: View {
    let snapshot: NetworkFlowSnapshot
    let searchQuery: String
    let frozenIDs: Set<String>
    let expandedItemID: String?
    let endpointsByID: [String: [NetworkEndpoint]]
    let browserTabsByID: [String: BrowserTabSnapshot]
    let isLoadingEndpoints: Bool
    let iconProvider: (AppNetworkFlowItem) -> NSImage?
    let onToggleInspect: (AppNetworkFlowItem) -> Void
    let onAuthorizeBrowserTabs: (AppNetworkFlowItem) -> Void
    let onOpenAutomationSettings: () -> Void
    let onCopyEndpoint: (NetworkEndpoint) -> Void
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
            throughputCard

            if filteredItems.isEmpty {
                emptyView
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(filteredItems) { item in
                            let isExpanded = expandedItemID == item.id
                            NetworkFlowRowView(
                                item: item,
                                icon: iconProvider(item),
                                isFrozen: frozenIDs.contains(item.id),
                                isExpanded: isExpanded,
                                endpoints: endpointsByID[item.id] ?? [],
                                browserTabs: browserTabsByID[item.id],
                                isLoadingEndpoints: isExpanded && isLoadingEndpoints,
                                onToggleInspect: { onToggleInspect(item) },
                                onAuthorizeBrowserTabs: { onAuthorizeBrowserTabs(item) },
                                onOpenAutomationSettings: onOpenAutomationSettings,
                                onCopyEndpoint: onCopyEndpoint,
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
            Text("Clique sur une ligne pour inspecter les IPs et ports distants actifs.")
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
    let isExpanded: Bool
    let endpoints: [NetworkEndpoint]
    let browserTabs: BrowserTabSnapshot?
    let isLoadingEndpoints: Bool
    let onToggleInspect: () -> Void
    let onAuthorizeBrowserTabs: () -> Void
    let onOpenAutomationSettings: () -> Void
    let onCopyEndpoint: (NetworkEndpoint) -> Void
    let onToggleFreeze: () -> Void
    let onToggleTrust: () -> Void
    let onQuit: (TerminationMode) -> Void

    @State private var isHovering = false

    private var inlineSitePill: (label: String, symbol: String, color: Color, tooltip: String)? {
        if let tab = browserTabs?.primaryTab {
            let color = siteAccentColor(siteName: tab.siteName, category: tab.category)
            let tip = tab.title == tab.siteName ? tab.url : "\(tab.title) (\(tab.domain))"
            return (tab.siteName, tab.category.symbolName, color, tip)
        }
        // Zero-permission fallback: if endpoints already revealed a streaming service (YouTube, Twitch, Netflix...)
        if let streamEp = endpoints.first(where: { ep in
            guard let org = ep.organization else { return false }
            return EndpointIntelligence.streamingServices.contains(org)
        }), let org = streamEp.organization {
            let color = siteAccentColor(siteName: org, category: .video)
            return (org, "play.rectangle.fill", color, streamEp.resolvedHostname ?? streamEp.displayAddress)
        }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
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

                        if let site = inlineSitePill {
                            HStack(spacing: 3) {
                                Image(systemName: site.symbol)
                                    .font(.system(size: 8, weight: .semibold))
                                Text(site.label)
                                    .font(.system(size: 8.5, weight: .semibold))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(site.color)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(site.color.opacity(0.13), in: Capsule())
                            .help(site.tooltip)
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
                        HStack(spacing: 4) {
                            Text("Session : ↑ \(item.formattedSessionOut) · ↓ \(item.formattedSessionIn)")
                            Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                                .font(.system(size: 8, weight: .semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .font(.system(size: 10))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        onToggleInspect()
                    }
                }

                Spacer(minLength: 4)

                HStack(spacing: 6) {
                    if isHovering && !item.isProtected {
                        HStack(spacing: 3) {
                            Button(action: onToggleFreeze) {
                                Image(systemName: isFrozen ? "play.fill" : "snowflake")
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(.cyan)
                                    .frame(width: 20, height: 20)
                                    .background(.cyan.opacity(0.13), in: RoundedRectangle(cornerRadius: 5.5))
                            }
                            .buttonStyle(.plain)
                            .help(isFrozen ? "Reprendre" : "Geler (coupe instantanément l’envoi sans fermer)")

                            Button(action: onToggleTrust) {
                                Image(systemName: item.isTrusted ? "checkmark.shield.fill" : "checkmark.shield")
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(item.isTrusted ? .blue : .secondary)
                                    .frame(width: 20, height: 20)
                                    .background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 5.5))
                            }
                            .buttonStyle(.plain)
                            .help(item.isTrusted ? "Retirer des apps réseau approuvées" : "Approuver (ignorer les alertes d’envoi)")

                            Button {
                                let force = NSEvent.modifierFlags.contains(.option)
                                onQuit(force ? .force : .graceful)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(.red)
                                    .frame(width: 20, height: 20)
                                    .background(.red.opacity(0.13), in: RoundedRectangle(cornerRadius: 5.5))
                            }
                            .buttonStyle(.plain)
                            .help("Fermer (⌥ + clic pour forcer)")
                        }
                        .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: .trailing)))
                    }

                    VStack(alignment: .trailing, spacing: 2) {
                        Text("↑ \(item.formattedOutRate)")
                            .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .contentTransition(.numericText())
                            .animation(.smooth(duration: 0.35), value: item.formattedOutRate)
                            .foregroundStyle(outboundColor)
                        Text("↓ \(item.formattedInRate)")
                            .font(.system(size: 9.5, weight: .medium))
                            .monospacedDigit()
                            .contentTransition(.numericText())
                            .animation(.smooth(duration: 0.35), value: item.formattedInRate)
                            .foregroundStyle(.tertiary)
                    }
                    .frame(minWidth: 64, alignment: .trailing)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            onToggleInspect()
                        }
                    }
                }
                .layoutPriority(1)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6.5)

            // Expandable Remote Connections Inspector (`lsof -n -P -i`)
            if isExpanded {
                remoteEndpointsDrawer
                    .padding(.horizontal, 10)
                    .padding(.bottom, 8)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .background(
            RoundedRectangle(cornerRadius: WattTheme.rowRadius, style: .continuous)
                .fill(rowBackground)
        )
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.12)) {
                isHovering = hovering
            }
        }
        .contextMenu {
            Button(isExpanded ? "Masquer les destinations" : "Inspecter les destinations (IP/Ports)") {
                onToggleInspect()
            }
            if !item.isProtected {
                Divider()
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

    private var remoteEndpointsDrawer: some View {
        VStack(alignment: .leading, spacing: 5) {
            Divider()
                .padding(.bottom, 1)

            if isLoadingEndpoints {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("Inspection des pages et connexions…")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
            } else {
                // 1. Browser Pages Section (Safari, Chrome, Arc, Brave, Edge…)
                if let browserTabs {
                    browserPagesSection(browserTabs)
                }

                // 2. Remote Servers & Verdicts Section
                if endpoints.isEmpty {
                    Text("Aucune connexion distante active à cet instant.")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                } else {
                    Text("DESTINATIONS DISTANTES (\(endpoints.count))")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .tracking(0.4)
                        .padding(.top, browserTabs != nil ? 3 : 0)

                    ForEach(endpoints.prefix(6)) { ep in
                        let vColor = verdictColor(ep.verdict)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(vColor)
                                    .frame(width: 5.5, height: 5.5)

                                Text(ep.primaryTitle)
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)

                                Text(ep.verdict.label)
                                    .font(.system(size: 8.5, weight: .semibold))
                                    .foregroundStyle(vColor)
                                    .padding(.horizontal, 4.5)
                                    .padding(.vertical, 1)
                                    .background(vColor.opacity(0.13), in: Capsule())

                                Spacer(minLength: 4)

                                if ep.totalBytes >= 1024 {
                                    Text(formatEndpointTraffic(ep))
                                        .font(.system(size: 8.5, weight: .medium))
                                        .monospacedDigit()
                                        .foregroundStyle(.secondary)
                                }

                                Text(ep.serviceHint ?? "\(ep.transport) :\(ep.remotePort)")
                                    .font(.system(size: 8.5, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 4.5)
                                    .padding(.vertical, 1)
                                    .background(.primary.opacity(0.06), in: Capsule())

                                Button {
                                    onCopyEndpoint(ep)
                                } label: {
                                    Image(systemName: "doc.on.doc")
                                        .font(.system(size: 9))
                                        .foregroundStyle(.tertiary)
                                }
                                .buttonStyle(.plain)
                                .help("Copier \(ep.displayAddress)")
                            }

                            HStack(spacing: 5) {
                                Text(ep.displayAddress)
                                    .font(.system(size: 9.5, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)

                                if ep.connectionCount > 1 {
                                    Text("×\(ep.connectionCount)")
                                        .font(.system(size: 9, weight: .medium))
                                        .monospacedDigit()
                                        .foregroundStyle(.tertiary)
                                }

                                if !ep.verdictReason.isEmpty {
                                    Text("· \(ep.verdictReason)")
                                        .font(.system(size: 9.5))
                                        .foregroundStyle(ep.verdict == .unusual ? AnyShapeStyle(.orange) : AnyShapeStyle(.tertiary))
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                }
                            }
                            .padding(.leading, 10)
                        }
                        .padding(.vertical, 2)
                        .help(ep.resolvedHostname.map { "\($0) (\(ep.displayAddress))" } ?? ep.displayAddress)
                    }

                    if endpoints.count > 6 {
                        Text("+ \(endpoints.count - 6) autre\(endpoints.count - 6 > 1 ? "s" : "") connexion\(endpoints.count - 6 > 1 ? "s" : "")")
                            .font(.system(size: 9.5))
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        }
        .padding(.leading, 33)
    }

    @ViewBuilder
    private func browserPagesSection(_ snap: BrowserTabSnapshot) -> some View {
        switch snap.permissionState {
        case .granted:
            VStack(alignment: .leading, spacing: 3.5) {
                Text("PAGES OUVERTES (\(snap.tabs.count))")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .tracking(0.4)

                if snap.tabs.isEmpty {
                    Text("Aucun onglet web détecté.")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.tertiary)
                } else {
                    ForEach(snap.tabs.prefix(4)) { tab in
                        let accent = siteAccentColor(siteName: tab.siteName, category: tab.category)
                        VStack(alignment: .leading, spacing: 1.5) {
                            HStack(spacing: 5) {
                                Image(systemName: tab.category.symbolName)
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(accent)
                                    .frame(width: 12)

                                Text(tab.siteName)
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)

                                if let hint = tab.matchHint {
                                    badge(hint, color: tab.category == .video ? accent : .green)
                                } else if tab.isActive {
                                    badge("Actif", color: .blue)
                                }

                                Spacer(minLength: 4)

                                if !tab.domain.isEmpty {
                                    Text(tab.domain)
                                        .font(.system(size: 9))
                                        .foregroundStyle(.tertiary)
                                        .lineLimit(1)
                                }
                            }

                            if tab.title.lowercased() != tab.siteName.lowercased() {
                                Text(tab.title)
                                    .font(.system(size: 9.5))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .padding(.leading, 17)
                            }
                        }
                        .padding(.vertical, 1.5)
                        .help("\(tab.title)\n\(tab.url)")
                    }

                    if snap.tabs.count > 4 {
                        Text("+ \(snap.tabs.count - 4) autre\(snap.tabs.count - 4 > 1 ? "s" : "") onglet\(snap.tabs.count - 4 > 1 ? "s" : "")")
                            .font(.system(size: 9.5))
                            .foregroundStyle(.tertiary)
                    }
                }
            }

        case .needsPermission:
            HStack(spacing: 6) {
                Image(systemName: "safari")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.blue)
                Text("Voir quelle page consomme (YouTube, Twitch…)")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button("Autoriser", action: onAuthorizeBrowserTabs)
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .font(.system(size: 9.5, weight: .semibold))
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 5)
            .background(.blue.opacity(0.08), in: RoundedRectangle(cornerRadius: 7, style: .continuous))

        case .denied:
            HStack(spacing: 6) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.orange)
                Text("Accès aux onglets de \(snap.browserName) refusé")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button("Réglages ↗", action: onOpenAutomationSettings)
                    .buttonStyle(.plain)
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.orange)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 4.5)
            .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 7, style: .continuous))

        case .unsupported:
            EmptyView()
        }
    }

    private func formatEndpointTraffic(_ ep: NetworkEndpoint) -> String {
        if ep.bytesIn >= ep.bytesOut {
            return "↓ \(AppNetworkFlowItem.formatBytes(ep.bytesIn))"
        }
        return "↑ \(AppNetworkFlowItem.formatBytes(ep.bytesOut))"
    }

    private func siteAccentColor(siteName: String, category: BrowserSiteCategory) -> Color {
        switch siteName {
        case "YouTube", "Netflix", "YouTube Music":
            return .red
        case "Twitch":
            return .purple
        case "Spotify", "Kick", "WhatsApp":
            return .green
        case "Disney+", "Prime Video", "GitHub":
            return .blue
        case "Claude", "Anthropic":
            return .orange
        default:
            switch category {
            case .video: return .pink
            case .audio: return .green
            case .ai: return .purple
            case .dev: return .blue
            case .social: return .indigo
            case .web: return .secondary
            }
        }
    }

    private func verdictColor(_ verdict: EndpointVerdict) -> Color {
        switch verdict {
        case .expected: return .green
        case .cloud: return .blue
        case .unusual: return .orange
        }
    }

    private var outboundColor: Color {
        if item.anomalyLevel == .alert { return .red }
        if item.anomalyLevel == .watch || item.bytesOutPerSec >= 100 * 1024 { return .orange }
        return item.bytesOutPerSec >= 1024 ? .primary : .secondary
    }

    private var rowBackground: Color {
        if item.anomalyLevel == .alert { return Color.red.opacity(isHovering || isExpanded ? 0.12 : 0.07) }
        if isFrozen { return Color.cyan.opacity(0.05) }
        if isExpanded { return Color.primary.opacity(0.045) }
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
