import SwiftUI
import WattMacCore

/// Native 24-hour battery analytics dashboard:
/// - 2×2 KPI summary cards (consumed %, average W & %/min, active time on battery, sleep drain)
/// - Interactive 24h battery level curve (0–100%) with charging zones and mouse scrubbing
/// - Interactive 24-bar hourly breakdown chart (macOS Battery Settings style)
struct BatteryHistory24hView: View {
    let summary: BatteryHistory24hSummary
    let battery: BatterySnapshot
    let isRefreshing: Bool
    let onRefresh: () -> Void
    let onBack: () -> Void

    @State private var hoveredSample: BatteryHistorySample?
    @State private var hoveredBucketID: Int?

    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm"
        return df
    }()

    var body: some View {
        VStack(spacing: 10) {
            headerBar

            ScrollView {
                VStack(spacing: 10) {
                    kpiGrid
                    batteryLevelChartCard
                    hourlyBarsCard
                    footerNote
                }
                .padding(.trailing, 8)
            }
            .scrollIndicators(.automatic)
        }
        .padding(13)
        .frame(width: WattTheme.popoverWidth, height: WattTheme.popoverHeight)
    }

    // MARK: - Top Navigation Header

    private var headerBar: some View {
        HStack(spacing: 8) {
            Button(action: onBack) {
                HStack(spacing: 3.5) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 10.5, weight: .semibold))
                    Text("Retour")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3.5)
                .background(.primary.opacity(0.06), in: Capsule())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.escape, modifiers: [])

            Spacer()

            HStack(spacing: 5) {
                Image(systemName: "chart.xyaxis.line")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.blue)
                Text("Historique 24h")
                    .font(.system(size: 12.5, weight: .semibold))
            }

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
            .frame(width: 56, alignment: .trailing)
            .help("Actualiser l’historique système (24h)")
        }
    }

    // MARK: - 2×2 KPI Grid

    private var kpiGrid: some View {
        let cols = [GridItem(.flexible(), spacing: 7), GridItem(.flexible(), spacing: 7)]
        return LazyVGrid(columns: cols, spacing: 7) {
            kpiCard(
                title: "BATTERIE UTILISÉE",
                symbol: "battery.50percent",
                accent: .orange,
                value: summary.totalPercentDrained > 0 ? "-\(summary.totalPercentDrained)%" : "0%",
                subtitle: summary.totalPercentCharged > 0
                    ? "+\(summary.totalPercentCharged)% rechargés"
                    : minMaxText
            )

            kpiCard(
                title: "CONSO MOYENNE",
                symbol: "bolt.fill",
                accent: .blue,
                value: summary.averageWatts.map { String(format: "%.1f W", $0) } ?? "—",
                subtitle: avgConsumptionSubtitle
            )

            kpiCard(
                title: "TEMPS SUR BATTERIE",
                symbol: "clock.fill",
                accent: .indigo,
                value: summary.onBatteryMinutes > 0
                    ? BatterySnapshot.formatDuration(minutes: summary.onBatteryMinutes)
                    : (battery.isOnBattery ? "< 1 min" : "0 min"),
                subtitle: summary.onACMinutes > 0
                    ? "Secteur : \(BatterySnapshot.formatDuration(minutes: summary.onACMinutes))"
                    : "Activité hors veille"
            )

            kpiCard(
                title: "DRAIN EN VEILLE",
                symbol: "moon.zzz.fill",
                accent: summary.sleepPercentDrained > 5 ? .orange : .green,
                value: "-\(summary.sleepPercentDrained)%",
                subtitle: summary.sleepPercentDrained <= 3 ? "Veille saine" : "Perte capot fermé"
            )
        }
    }

    private var avgConsumptionSubtitle: String {
        if let ppm = summary.averagePercentPerMinute {
            return "\(BatterySnapshot.formatPercentPerMinute(ppm)) · \(BatterySnapshot.formatPercentPerHour(ppm * 60.0))"
        }
        if let peak = summary.peakWatts {
            return String(format: "Pic %.1f W", peak)
        }
        return "Collecte en cours…"
    }

    private var minMaxText: String {
        if let lo = summary.minPercentage, let hi = summary.maxPercentage {
            return "Min \(lo)% · Max \(hi)%"
        }
        return "Dernières 24h"
    }

    private func kpiCard(title: String, symbol: String, accent: Color, value: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(accent)
                Text(title)
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .tracking(0.35)
                    .lineLimit(1)
            }

            Text(value)
                .font(.system(size: 16, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.primary)

            Text(subtitle)
                .font(.system(size: 9.5))
                .monospacedDigit()
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(.primary.opacity(0.06), lineWidth: 1)
        )
    }

    // MARK: - Interactive 24h Battery Level Curve (0–100%)

    private var batteryLevelChartCard: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                if let hovered = hoveredSample {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(hovered.isCharging ? Color.green : Color.blue)
                            .frame(width: 6, height: 6)
                        Text("\(Self.timeFormatter.string(from: hovered.timestamp)) · \(hovered.percentage)%")
                            .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                        if let w = hovered.watts {
                            Text(String(format: "· %.1f W", w))
                                .font(.system(size: 10, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        Text(hovered.isCharging ? "Charge" : (hovered.isPluggedIn ? "Secteur" : "Batterie"))
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(hovered.isCharging ? .green : .secondary)
                            .padding(.horizontal, 4.5)
                            .padding(.vertical, 1)
                            .background((hovered.isCharging ? Color.green : Color.secondary).opacity(0.13), in: Capsule())
                    }
                } else {
                    Text("NIVEAU DE BATTERIE (24H)")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .tracking(0.4)
                    Spacer()
                    Text(minMaxText)
                        .font(.system(size: 9.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                }
            }
            .frame(height: 15)

            if summary.samples.count < 2 {
                HStack {
                    Spacer()
                    Text("Collecte des points 24h en cours…")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                    Spacer()
                }
                .frame(height: 108)
            } else {
                GeometryReader { geo in
                    let plotWidth = max(1, geo.size.width - 28)
                    let plotHeight = geo.size.height
                    let span = max(1, summary.windowEnd.timeIntervalSince(summary.windowStart))

                    ZStack(alignment: .topLeading) {
                        Canvas { ctx, size in
                            let w = max(1, size.width - 28)
                            let h = size.height

                            // 1. Horizontal gridlines at 100%, 50%, 0%
                            for pct in [0.0, 50.0, 100.0] {
                                let y = h * (1.0 - pct / 100.0)
                                var grid = Path()
                                grid.move(to: CGPoint(x: 0, y: y))
                                grid.addLine(to: CGPoint(x: w, y: y))
                                ctx.stroke(
                                    grid,
                                    with: .color(.primary.opacity(0.08)),
                                    style: StrokeStyle(lineWidth: 0.7, dash: pct == 50 ? [3, 3] : [])
                                )
                            }

                            let pts: [(pt: CGPoint, sample: BatteryHistorySample)] = summary.samples.map { s in
                                let normX = max(0, min(1, s.timestamp.timeIntervalSince(summary.windowStart) / span))
                                let normY = max(0, min(1, Double(s.percentage) / 100.0))
                                return (CGPoint(x: normX * w, y: (1.0 - normY) * h), s)
                            }
                            guard pts.count >= 2 else { return }

                            // 2. Subtle green bands behind charging intervals
                            for i in 1..<pts.count {
                                if pts[i - 1].sample.isCharging || pts[i].sample.isCharging {
                                    let x0 = pts[i - 1].pt.x
                                    let x1 = pts[i].pt.x
                                    if x1 > x0 {
                                        let rect = CGRect(x: x0, y: 0, width: x1 - x0, height: h)
                                        ctx.fill(Path(rect), with: .color(.green.opacity(0.09)))
                                    }
                                }
                            }

                            // 3. Soft gradient fill under curve
                            var area = Path()
                            area.move(to: CGPoint(x: pts[0].pt.x, y: h))
                            area.addLine(to: pts[0].pt)
                            for entry in pts.dropFirst() {
                                area.addLine(to: entry.pt)
                            }
                            area.addLine(to: CGPoint(x: pts.last!.pt.x, y: h))
                            area.closeSubpath()
                            ctx.fill(
                                area,
                                with: .linearGradient(
                                    Gradient(colors: [Color.blue.opacity(0.24), Color.blue.opacity(0.02)]),
                                    startPoint: CGPoint(x: 0, y: 0),
                                    endPoint: CGPoint(x: 0, y: h)
                                )
                            )

                            // 4. Colored polyline segments (green when charging, blue/orange on battery)
                            for i in 1..<pts.count {
                                var seg = Path()
                                seg.move(to: pts[i - 1].pt)
                                seg.addLine(to: pts[i].pt)
                                let segColor: Color = (pts[i - 1].sample.isCharging || pts[i].sample.isCharging)
                                    ? .green
                                    : (pts[i].sample.percentage <= 20 ? .orange : .blue)
                                ctx.stroke(
                                    seg,
                                    with: .color(segColor),
                                    style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round)
                                )
                            }

                            // 5. Hover scrub hairline + dot
                            if let hov = hoveredSample {
                                let nx = max(0, min(1, hov.timestamp.timeIntervalSince(summary.windowStart) / span))
                                let ny = max(0, min(1, Double(hov.percentage) / 100.0))
                                let hx = nx * w
                                let hy = (1.0 - ny) * h

                                var guide = Path()
                                guide.move(to: CGPoint(x: hx, y: 0))
                                guide.addLine(to: CGPoint(x: hx, y: h))
                                ctx.stroke(guide, with: .color(.primary.opacity(0.28)), lineWidth: 1)

                                let dotRect = CGRect(x: hx - 3.5, y: hy - 3.5, width: 7, height: 7)
                                ctx.fill(Path(ellipseIn: dotRect), with: .color(hov.isCharging ? .green : .blue))
                                ctx.stroke(Path(ellipseIn: dotRect), with: .color(.white), lineWidth: 1.5)
                            }
                        }

                        // Right Y-axis percentage labels
                        VStack {
                            Text("100%")
                            Spacer()
                            Text("50%")
                            Spacer()
                            Text("0%")
                        }
                        .font(.system(size: 8.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                        .frame(width: 24, height: plotHeight, alignment: .trailing)
                        .offset(x: plotWidth + 4)
                    }
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let loc):
                            let ratio = max(0, min(1, loc.x / plotWidth))
                            let targetDate = summary.windowStart.addingTimeInterval(ratio * span)
                            hoveredSample = nearestSample(to: targetDate)
                        case .ended:
                            hoveredSample = nil
                        }
                    }
                }
                .frame(height: 108)

                // X-axis relative markers
                HStack {
                    Text("-24h")
                    Spacer()
                    Text("-18h")
                    Spacer()
                    Text("-12h")
                    Spacer()
                    Text("-6h")
                    Spacer()
                    Text("Maint.")
                }
                .font(.system(size: 8.5, weight: .medium))
                .foregroundStyle(.tertiary)
                .padding(.trailing, 28)
            }
        }
        .padding(10)
        .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: WattTheme.cardRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: WattTheme.cardRadius, style: .continuous)
                .strokeBorder(.primary.opacity(0.06), lineWidth: 1)
        )
    }

    private func nearestSample(to target: Date) -> BatteryHistorySample? {
        summary.samples.min { lhs, rhs in
            abs(lhs.timestamp.timeIntervalSince(target)) < abs(rhs.timestamp.timeIntervalSince(target))
        }
    }

    // MARK: - 24 Hourly Bars (macOS Battery Settings Style)

    private var hourlyBarsCard: some View {
        let buckets = summary.hourlyBuckets
        let maxMetric: Double = max(
            1.0,
            buckets.map { barMagnitude($0) }.max() ?? 1.0
        )
        let hoveredBucket = hoveredBucketID.flatMap { id in buckets.first { $0.id == id } }

        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                if let hb = hoveredBucket {
                    Text("\(hb.hourLabel) · \(bucketReadout(hb))")
                        .font(.system(size: 10, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(hb.isChargingDominant ? .green : .primary)
                        .lineLimit(1)
                } else {
                    Text("ACTIVITÉ PAR HEURE (24H)")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .tracking(0.4)
                    Spacer()
                    HStack(spacing: 8) {
                        legendMicro(color: .blue, label: "Batterie")
                        legendMicro(color: .green, label: "Charge")
                    }
                }
            }
            .frame(height: 14)

            HStack(alignment: .bottom, spacing: 3) {
                ForEach(buckets) { bucket in
                    let mag = barMagnitude(bucket)
                    let frac = bucket.hasData ? max(0.08, min(1.0, mag / maxMetric)) : 0.0
                    let isHovered = (hoveredBucketID == bucket.id)
                    let barColor: Color = bucket.isChargingDominant
                        ? .green
                        : (bucket.percentDrained >= 15 ? .orange : .blue)

                    VStack(spacing: 0) {
                        Spacer(minLength: 0)
                        RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                            .fill(
                                bucket.hasData
                                    ? barColor.opacity(isHovered ? 1.0 : 0.72)
                                    : Color.primary.opacity(0.06)
                            )
                            .frame(height: bucket.hasData ? max(4, 52 * frac) : 3)
                    }
                    .frame(maxWidth: .infinity, maxHeight: 54)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(isHovered ? Color.primary.opacity(0.08) : Color.clear)
                    )
                    .contentShape(Rectangle())
                    .onHover { inside in
                        hoveredBucketID = inside ? bucket.id : (hoveredBucketID == bucket.id ? nil : hoveredBucketID)
                    }
                }
            }
            .frame(height: 58)

            // Hour tick labels every 6 hours
            if buckets.count == 24 {
                HStack {
                    Text(buckets[0].hourLabel)
                    Spacer()
                    Text(buckets[6].hourLabel)
                    Spacer()
                    Text(buckets[12].hourLabel)
                    Spacer()
                    Text(buckets[18].hourLabel)
                    Spacer()
                    Text(buckets[23].hourLabel)
                }
                .font(.system(size: 8.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.tertiary)
            }
        }
        .padding(10)
        .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: WattTheme.cardRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: WattTheme.cardRadius, style: .continuous)
                .strokeBorder(.primary.opacity(0.06), lineWidth: 1)
        )
    }

    private func barMagnitude(_ bucket: HourlyBatteryBucket) -> Double {
        if bucket.percentDrained > 0 {
            return Double(bucket.percentDrained)
        }
        if bucket.percentCharged > 0 {
            return Double(bucket.percentCharged)
        }
        if let w = bucket.avgWatts {
            return max(1.0, w * 0.5)
        }
        return bucket.hasData ? 1.0 : 0.0
    }

    private func bucketReadout(_ bucket: HourlyBatteryBucket) -> String {
        var parts: [String] = []
        if bucket.percentDrained > 0 {
            parts.append("-\(bucket.percentDrained)%")
        }
        if bucket.percentCharged > 0 {
            parts.append("+\(bucket.percentCharged)%")
        }
        if let w = bucket.avgWatts {
            parts.append(String(format: "%.1f W moy.", w))
        }
        if let pct = bucket.avgPercentage, parts.isEmpty {
            parts.append("Niveau \(pct)%")
        }
        return parts.isEmpty ? "Veille / aucune donnée" : parts.joined(separator: " · ")
    }

    private func legendMicro(color: Color, label: String) -> some View {
        HStack(spacing: 3) {
            Circle().fill(color).frame(width: 5, height: 5)
            Text(label)
                .font(.system(size: 8.5))
                .foregroundStyle(.tertiary)
        }
    }

    // MARK: - Footer

    private var footerNote: some View {
        HStack {
            Text("Stocké en local · \(summary.liveSampleCount) pts WattMac · \(summary.pmsetSampleCount) pts macOS")
                .font(.system(size: 9.5))
                .foregroundStyle(.tertiary)
            Spacer()
        }
        .padding(.horizontal, 2)
    }
}
