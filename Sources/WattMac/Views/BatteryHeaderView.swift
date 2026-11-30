import SwiftUI
import WattMacCore

struct BatteryHeaderView: View {
    let battery: BatterySnapshot
    let learnedParams: LearnedPowerParameters
    let lastCalibrationUpdate: Date?
    let hasMissingPermissions: Bool
    let wattHistory: [WattHistoryPoint]
    let appsWatts: Double
    let backgroundWatts: Double
    let usbWatts: Double
    let usbDevices: [USBDevicePower]
    let baselineWatts: Double
    let frozenCount: Int
    let isRefreshing: Bool
    let showWattsInMenuBar: Bool
    let vampireAlertsEnabled: Bool
    let outboundAlertsEnabled: Bool
    let autoLowBatteryEnabled: Bool
    let autoPlugInPerfEnabled: Bool
    let launchAtLoginEnabled: Bool
    let onRefresh: () -> Void
    let onToggleMenuBarWatts: () -> Void
    let onToggleVampireAlerts: () -> Void
    let onToggleOutboundAlerts: () -> Void
    let onToggleAutoLowBattery: () -> Void
    let onToggleAutoPlugInPerf: () -> Void
    let onToggleLaunchAtLogin: () -> Void
    let onOpenPermissions: () -> Void
    let onResumeAllFrozen: () -> Void
    let onResetCalibration: () -> Void
    let onQuitApp: () -> Void

    var body: some View {
        VStack(spacing: 9) {
            // Top minimal title bar + calibration pill + actions
            HStack(spacing: 7) {
                HStack(spacing: 5) {
                    Image(systemName: "bolt.circle.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(WattTheme.color(for: battery.systemWatts))
                    Text("WattMac")
                        .font(.system(size: 13, weight: .semibold))
                }

                calibrationPill

                Spacer()

                Button(action: onRefresh) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isRefreshing ? 360 : 0))
                        .animation(
                            isRefreshing ? .linear(duration: 0.7).repeatForever(autoreverses: false) : .default,
                            value: isRefreshing
                        )
                }
                .buttonStyle(.plain)
                .keyboardShortcut("r", modifiers: .command)
                .help("Actualiser (⌘R)")

                Menu {
                    Section("Modèle adaptatif (apprentissage continu)") {
                        Text("\(learnedParams.calibrationLabel) · \(learnedParams.calibrationPercent)%")
                        Text("\(learnedParams.sampleCount) mesures · \(learnedParams.causalEventCount) actions apprises")
                        if let lastUpdate = lastCalibrationUpdate {
                            let secs = max(0, Int(Date().timeIntervalSince(lastUpdate)))
                            Text("Calibration continue active (maj il y a \(secs)s)")
                        } else {
                            Text("Calibration continue active (fenêtre 2s / 60s)")
                        }
                        if learnedParams.sampleCount >= 5 {
                            Text(String(format: "Erreur moy. ±%.1f W · CPU %.1f W/cœur", learnedParams.emaAbsErrorWatts, learnedParams.wCpuPerCore))
                        }
                        if !learnedParams.appProfiles.isEmpty {
                            Text("\(learnedParams.appProfiles.count) profil\(learnedParams.appProfiles.count > 1 ? "s" : "") GPU/média appris")
                        }
                    }

                    Divider()

                    Section("Automatisation") {
                        Toggle(isOn: Binding(get: { vampireAlertsEnabled }, set: { _ in onToggleVampireAlerts() })) {
                            Text("Alertes « Vampire » (conso élevée)")
                        }
                        Toggle(isOn: Binding(get: { outboundAlertsEnabled }, set: { _ in onToggleOutboundAlerts() })) {
                            Text("Alertes flux sortants anormaux")
                        }
                        Toggle(isOn: Binding(get: { autoLowBatteryEnabled }, set: { _ in onToggleAutoLowBattery() })) {
                            Text("Auto-Éco sous 20% de batterie")
                        }
                        Toggle(isOn: Binding(get: { autoPlugInPerfEnabled }, set: { _ in onToggleAutoPlugInPerf() })) {
                            Text("Auto-Perf au branchement secteur")
                        }
                    }

                    Divider()

                    Section("App · Raccourci ⌥⌘W") {
                        Button(hasMissingPermissions ? "Autorisations & Installation… ⚠️" : "Autorisations & Installation…", action: onOpenPermissions)
                        Toggle(isOn: Binding(get: { showWattsInMenuBar }, set: { _ in onToggleMenuBarWatts() })) {
                            Text("Afficher les Watts dans la barre")
                        }
                        Toggle(isOn: Binding(get: { launchAtLoginEnabled }, set: { _ in onToggleLaunchAtLogin() })) {
                            Text("Lancer au démarrage")
                        }
                        if frozenCount > 0 {
                            Button("Reprendre les \(frozenCount) apps gelées", action: onResumeAllFrozen)
                        }
                        Button("Réinitialiser la calibration", action: onResetCalibration)
                    }

                    Divider()

                    Button("Quitter WattMac", role: .destructive, action: onQuitApp)
                } label: {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "ellipsis.circle")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                        if hasMissingPermissions {
                            Circle()
                                .fill(Color.orange)
                                .frame(width: 5, height: 5)
                                .offset(x: 2, y: -1)
                        }
                    }
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Options, Auto-Pilot & calibration")
            }

            // Hero telemetry card: Watts + subtle sparkline + Battery + stacked breakdown
            VStack(spacing: 9) {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text("CONSOMMATION")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .tracking(0.5)
                            statusPill
                        }

                        HStack(alignment: .bottom, spacing: 10) {
                            Text(battery.formattedWatts)
                                .font(.system(size: 26, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                                .contentTransition(.numericText())
                                .animation(.snappy(duration: 0.25), value: battery.formattedWatts)
                                .foregroundStyle(.primary)

                            if wattHistory.count >= 2 {
                                WattSparklineView(
                                    points: wattHistory,
                                    accentColor: WattTheme.color(for: battery.systemWatts)
                                )
                                .frame(width: 72, height: 22)
                                .padding(.bottom, 4)
                                .help("Évolution de la conso en Watts (points verts = Clean)")
                            }
                        }

                        if let rateSummary = batteryRateSummary {
                            HStack(spacing: 4) {
                                Text(rateSummary.primary)
                                    .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                                    .monospacedDigit()
                                    .contentTransition(.numericText())
                                    .foregroundStyle(rateSummary.color)
                                Text("· \(rateSummary.perHour)")
                                    .font(.system(size: 10, weight: .medium))
                                    .monospacedDigit()
                                    .foregroundStyle(.tertiary)
                            }
                            .help(rateSummary.tooltip)
                        }
                    }

                    Spacer(minLength: 4)

                    Divider()
                        .frame(height: 42)

                    // Battery status
                    VStack(alignment: .trailing, spacing: 2.5) {
                        if battery.hasBattery {
                            Text("\(battery.percentage)%")
                                .font(.system(size: 20, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                                .contentTransition(.numericText())
                                .animation(.snappy(duration: 0.25), value: battery.percentage)
                                .foregroundStyle(WattTheme.batteryColor(for: battery.percentage, state: battery.state))

                            if let remaining = battery.formattedTimeRemaining {
                                Text(battery.state == .charging ? "\(remaining) charge" : "\(remaining) rest.")
                                    .font(.system(size: 10.5, weight: .medium))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            } else {
                                Text(stateDescription)
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(.secondary)
                            }

                            if let meta = batteryMicroMeta {
                                Text(meta)
                                    .font(.system(size: 9.5))
                                    .foregroundStyle(.tertiary)
                                    .monospacedDigit()
                            }
                        } else {
                            Text("Secteur")
                                .font(.system(size: 15, weight: .semibold))
                            Text("Sans batterie")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(minWidth: 88, alignment: .trailing)
                }

                // Stacked proportion bar: Apps vs Background vs USB-C (when connected) vs Screen/OS
                if battery.systemWatts >= 0.1 {
                    VStack(spacing: 4) {
                        stackedBreakdownBar

                        HStack(spacing: 8) {
                            legendDot(color: .blue, label: "Apps", watts: appsWatts)
                            legendDot(color: .orange, label: "Fond", watts: backgroundWatts)
                            if usbWatts >= 0.1 || !usbDevices.isEmpty {
                                legendDot(color: .purple, label: usbLegendLabel, watts: usbWatts)
                                    .help(usbTooltip)
                            }
                            Spacer(minLength: 2)
                            legendDot(color: .secondary.opacity(0.5), label: "Écran/OS", watts: baselineWatts)
                        }
                    }
                }
            }
            .padding(11)
            .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: WattTheme.cardRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: WattTheme.cardRadius, style: .continuous)
                    .strokeBorder(.primary.opacity(0.07), lineWidth: 1)
            )
        }
    }

    private var calibrationPill: some View {
        let pct = learnedParams.calibrationPercent
        let tint: Color = pct >= 60 ? .green : (pct >= 15 ? .blue : .secondary)
        let label = pct >= 90 ? "IA \(pct)%" : "Calib. \(pct)%"

        return HStack(spacing: 3) {
            Image(systemName: "waveform.path.ecg")
                .font(.system(size: 8.5, weight: .semibold))
            Text(label)
                .font(.system(size: 9.5, weight: .semibold))
                .monospacedDigit()
                .contentTransition(.numericText())
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(tint.opacity(0.11), in: Capsule())
        .help(calibrationTooltip)
    }

    private var calibrationTooltip: String {
        var lines = [
            "Modèle adaptatif sur ce Mac : \(learnedParams.calibrationLabel) (\(learnedParams.calibrationPercent)%)",
            "\(learnedParams.sampleCount) observations · \(learnedParams.causalEventCount) actions causales"
        ]
        if learnedParams.sampleCount >= 5 {
            lines.append(String(
                format: "Plancher %.1f W · Écran max %.1f W · CPU %.1f W/cœur · Erreur ±%.1f W",
                learnedParams.wIdle, learnedParams.wScreenFull, learnedParams.wCpuPerCore, learnedParams.emaAbsErrorWatts
            ))
        }
        return lines.joined(separator: "\n")
    }

    private var usbLegendLabel: String {
        if usbDevices.count == 1, let only = usbDevices.first, only.name.count <= 8 {
            return only.name
        }
        return "USB-C"
    }

    private var usbTooltip: String {
        guard !usbDevices.isEmpty else { return "Périphériques USB-C branchés" }
        return usbDevices
            .map { "\($0.name) · \($0.formattedAllocated)" }
            .joined(separator: "\n")
    }

    private var stackedBreakdownBar: some View {
        let total = max(appsWatts + backgroundWatts + usbWatts + baselineWatts, 0.1)
        let appsRatio = min(max(appsWatts / total, 0), 1)
        let bgRatio = min(max(backgroundWatts / total, 0), 1 - appsRatio)
        let usbRatio = min(max(usbWatts / total, 0), 1 - appsRatio - bgRatio)
        let osRatio = max(0, 1 - appsRatio - bgRatio - usbRatio)

        return GeometryReader { geo in
            HStack(spacing: 1.5) {
                if appsRatio > 0.01 {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Color.blue.gradient)
                        .frame(width: max(4, geo.size.width * appsRatio - 1))
                }
                if bgRatio > 0.01 {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Color.orange.gradient)
                        .frame(width: max(4, geo.size.width * bgRatio - 1))
                }
                if usbRatio > 0.01 {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Color.purple.gradient)
                        .frame(width: max(4, geo.size.width * usbRatio - 1))
                }
                if osRatio > 0.01 {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Color.secondary.opacity(0.28))
                        .frame(maxWidth: .infinity)
                }
            }
            .animation(.easeInOut(duration: 0.3), value: appsWatts)
            .animation(.easeInOut(duration: 0.3), value: backgroundWatts)
            .animation(.easeInOut(duration: 0.3), value: usbWatts)
        }
        .frame(height: 5)
        .clipShape(Capsule())
    }

    private func legendDot(color: Color, label: String, watts: Double) -> some View {
        let ppmText = battery.percentPerMinute(forWatts: watts).map {
            let pph = BatterySnapshot.formatPercentPerHour($0 * 60.0)
            return "\(BatterySnapshot.formatPercentPerMinute($0)) (≈ \(pph))"
        }
        return HStack(spacing: 3.5) {
            Circle()
                .fill(color)
                .frame(width: 5.5, height: 5.5)
            Text("\(label) \(String(format: "%.1fW", watts))")
                .font(.system(size: 9.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .help(ppmText.map { "\(label) : \(String(format: "%.1f W", watts)) · \($0)" } ?? "\(label) : \(String(format: "%.1f W", watts))")
    }

    private var batteryRateSummary: (primary: String, perHour: String, color: Color, tooltip: String)? {
        if let flowPPM = battery.batteryFlowPercentPerMinute {
            let isCharging = flowPPM >= 0
            let primary = BatterySnapshot.formatPercentPerMinute(flowPPM, signed: true)
            let pph = BatterySnapshot.formatPercentPerHour(abs(flowPPM) * 60.0)
            let color: Color = isCharging ? .green : WattTheme.color(for: battery.systemWatts)
            let tip = isCharging
                ? "Vitesse de recharge : \(primary) (≈ +\(pph))"
                : "Rythme de décharge : \(primary) (≈ -\(pph))"
            return (primary, isCharging ? "+\(pph)" : "-\(pph)", color, tip)
        }
        if let sysPPM = battery.systemPercentPerMinute {
            let primary = "≈ \(BatterySnapshot.formatPercentPerMinute(sysPPM))"
            let pph = BatterySnapshot.formatPercentPerHour(sysPPM * 60.0)
            return (primary, pph, .secondary, "Équivalent sur batterie : \(BatterySnapshot.formatPercentPerMinute(sysPPM)) (≈ \(pph))")
        }
        return nil
    }

    private var statusPill: some View {
        let (label, color): (String, Color) = switch battery.state {
        case .battery: ("Batterie", .orange)
        case .charging: ("Charge", .green)
        case .charged: ("Chargée", .green)
        case .acPower: ("Secteur", .blue)
        case .unknown: ("—", .secondary)
        }

        return Text(label)
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 5.5)
            .padding(.vertical, 1.5)
            .background(color.opacity(0.14), in: Capsule())
    }

    private var stateDescription: String {
        switch battery.state {
        case .battery: return "Calcul…"
        case .charging: return "En charge"
        case .charged: return "Batterie pleine"
        case .acPower: return "Sur secteur"
        case .unknown: return "—"
        }
    }

    private var batteryMicroMeta: String? {
        var parts: [String] = []
        if let health = battery.healthPercentage {
            parts.append("Santé \(health)%")
        }
        if let temp = battery.temperatureCelsius {
            parts.append(String(format: "%.0f°C", temp))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// Minimalist native SwiftUI sparkline visualizing live Watt trend + Clean markers.
private struct WattSparklineView: View {
    let points: [WattHistoryPoint]
    let accentColor: Color

    var body: some View {
        GeometryReader { geo in
            let values = points.map(\.watts)
            let minVal = max(0, (values.min() ?? 0) - 1.5)
            let maxVal = max(minVal + 3.0, (values.max() ?? 10) + 1.0)
            let span = maxVal - minVal
            let count = max(points.count - 1, 1)

            let coords: [CGPoint] = points.enumerated().map { idx, pt in
                let x = geo.size.width * CGFloat(idx) / CGFloat(count)
                let normY = (pt.watts - minVal) / span
                let y = geo.size.height * (1.0 - CGFloat(normY))
                return CGPoint(x: x, y: max(2, min(geo.size.height - 2, y)))
            }

            ZStack {
                // Soft gradient area under curve
                Path { path in
                    guard let first = coords.first, let last = coords.last else { return }
                    path.move(to: CGPoint(x: first.x, y: geo.size.height))
                    path.addLine(to: first)
                    for pt in coords.dropFirst() {
                        path.addLine(to: pt)
                    }
                    path.addLine(to: CGPoint(x: last.x, y: geo.size.height))
                    path.closeSubpath()
                }
                .fill(
                    LinearGradient(
                        colors: [accentColor.opacity(0.24), accentColor.opacity(0.0)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )

                // Crisp curve line
                Path { path in
                    guard let first = coords.first else { return }
                    path.move(to: first)
                    for pt in coords.dropFirst() {
                        path.addLine(to: pt)
                    }
                }
                .stroke(accentColor.opacity(0.85), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))

                // Subtle green dots on Clean / Freeze moments
                ForEach(Array(points.enumerated()), id: \.element.id) { idx, pt in
                    if pt.markedClean, idx < coords.count {
                        Circle()
                            .fill(Color.green)
                            .frame(width: 4.5, height: 4.5)
                            .position(coords[idx])
                    }
                }
            }
        }
    }
}
