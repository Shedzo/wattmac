import SwiftUI
import WattMacCore

struct SessionPresetBarView: View {
    let activePreset: SessionPreset?
    let applyingPreset: SessionPreset?
    let maxBatterySavingsWatts: Double
    let balancedSavingsWatts: Double
    let activeReport: PresetApplyReport?
    let cleanableAllCount: Int
    let cleanableAllWatts: Double
    let cleanableBgCount: Int
    let cleanableBgWatts: Double
    let onSelectPreset: (SessionPreset) -> Void
    let onToggleLowPower: (Bool) -> Void
    let onCleanBackground: () -> Void
    let onCleanAll: () -> Void
    let onDismissFollowUp: () -> Void

    var body: some View {
        VStack(spacing: 7) {
            HStack(spacing: 7) {
                ForEach(SessionPreset.allCases) { preset in
                    presetButton(preset)
                }
            }

            if let report = activeReport, hasFollowUp(report) {
                followUpStrip(report)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(.easeInOut(duration: 0.18), value: activeReport)
    }

    private func presetButton(_ preset: SessionPreset) -> some View {
        let isSelected = activePreset == preset
        let isBusy = applyingPreset == preset
        let tint = color(for: preset)

        return Button {
            onSelectPreset(preset)
        } label: {
            VStack(spacing: 2.5) {
                HStack(spacing: 4) {
                    if isBusy {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Image(systemName: preset.symbolName)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(isSelected ? tint : .secondary)
                    }
                    Text(preset.title)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isSelected ? .primary : .secondary)
                        .lineLimit(1)
                }

                Text(subtitle(for: preset))
                    .font(.system(size: 9.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(subtitleColor(for: preset, isSelected: isSelected, tint: tint))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 7)
            .padding(.horizontal, 6)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(isSelected ? tint.opacity(0.14) : Color.primary.opacity(0.04))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(isSelected ? tint.opacity(0.45) : Color.primary.opacity(0.06), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .disabled(applyingPreset != nil)
        .help(preset.shortDescription)
    }

    private func hasFollowUp(_ report: PresetApplyReport) -> Bool {
        if report.suggestLowPowerToggle != nil { return true }
        if report.suggestCleanAllUnpinned && cleanableAllCount > 0 { return true }
        if report.suggestCleanBackgroundOnly && cleanableBgCount > 0 { return true }
        return !report.appliedActions.isEmpty
    }

    private func followUpStrip(_ report: PresetApplyReport) -> some View {
        let tint = color(for: report.preset)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(tint)
                Text(report.summaryText)
                    .font(.system(size: 10.5, weight: .medium))
                    .lineLimit(1)
                Spacer()
                Button(action: onDismissFollowUp) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
            }

            let showLowPower = report.suggestLowPowerToggle != nil
            let showCleanAll = report.suggestCleanAllUnpinned && cleanableAllCount > 0
            let showCleanBg = report.suggestCleanBackgroundOnly && cleanableBgCount > 0

            if showLowPower || showCleanAll || showCleanBg {
                HStack(spacing: 6) {
                    if let enableLP = report.suggestLowPowerToggle {
                        Button {
                            onToggleLowPower(enableLP)
                        } label: {
                            Label(
                                enableLP ? "Mode Éco macOS" : "Couper Mode Éco",
                                systemImage: "battery.100percent.bolt"
                            )
                            .font(.system(size: 10, weight: .semibold))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3.5)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }

                    if showCleanAll {
                        Button(action: onCleanAll) {
                            Text("Clean \(cleanableAllCount) (\(String(format: "-%.1fW", cleanableAllWatts)))")
                                .font(.system(size: 10, weight: .semibold))
                                .monospacedDigit()
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3.5)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.green)
                        .controlSize(.mini)
                    } else if showCleanBg {
                        Button(action: onCleanBackground) {
                            Text("Clean \(cleanableBgCount) fond (\(String(format: "-%.1fW", cleanableBgWatts)))")
                                .font(.system(size: 10, weight: .semibold))
                                .monospacedDigit()
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3.5)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }

                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(tint.opacity(0.20), lineWidth: 1)
        )
    }

    private func subtitle(for preset: SessionPreset) -> String {
        switch preset {
        case .maxBattery:
            if maxBatterySavingsWatts >= 0.2 {
                return String(format: "~-%.1f W", maxBatterySavingsWatts)
            }
            return "Éco max"
        case .balanced:
            if balancedSavingsWatts >= 0.2 {
                return String(format: "~-%.1f W", balancedSavingsWatts)
            }
            return "Équilibré"
        case .maxPerformance:
            return "Pleine perf"
        }
    }

    private func subtitleColor(for preset: SessionPreset, isSelected: Bool, tint: Color) -> Color {
        if preset == .maxBattery && maxBatterySavingsWatts >= 0.2 {
            return .green
        }
        if preset == .balanced && balancedSavingsWatts >= 0.2 {
            return .blue
        }
        return isSelected ? tint : .secondary
    }

    private func color(for preset: SessionPreset) -> Color {
        switch preset {
        case .maxBattery: return .green
        case .balanced: return .blue
        case .maxPerformance: return .orange
        }
    }
}
