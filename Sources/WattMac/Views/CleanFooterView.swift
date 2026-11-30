import AppKit
import SwiftUI
import WattMacCore

struct CleanFooterView: View {
    let currentWatts: Double
    let projectedWatts: Double
    let selectedCount: Int
    let totalCleanableCount: Int
    let selectedWatts: Double
    let selectedPercent: Int
    let selectedPercentPerMinute: Double?
    let gainMinutes: Int?
    let lastCleanResult: CleanResult?
    let onCleanSelected: (TerminationMode) -> Void
    let onCleanAll: (TerminationMode) -> Void
    let onDismissBanner: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            if let result = lastCleanResult {
                cleanResultBanner(result)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    if selectedCount > 0 {
                        HStack(spacing: 4) {
                            Text("\(selectedCount) sélect.")
                                .font(.system(size: 11, weight: .semibold))
                            if let ppm = selectedPercentPerMinute, ppm >= 0.005 {
                                Text("· \(BatterySnapshot.formatPercentPerMinute(-ppm, signed: true))")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.green)
                            } else if selectedPercent >= 1 {
                                Text("· -\(selectedPercent)%")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.green)
                            }
                            if let mins = gainMinutes {
                                Text("(\(BatterySnapshot.formatGain(minutes: mins)))")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.green)
                            }
                        }
                        .monospacedDigit()
                        .lineLimit(1)

                        if currentWatts >= 0.1 && selectedWatts >= 0.05 {
                            Text("\(String(format: "%.1f", currentWatts)) W → \(String(format: "%.1f", projectedWatts)) W  (-\(String(format: "%.1f", selectedWatts)) W)")
                                .font(.system(size: 10))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        } else {
                            Text("Prêt à nettoyer")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Text("Aucune sélection")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                        Text("Coche ou clique Tout clean")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                    }
                }

                Spacer(minLength: 4)

                if totalCleanableCount > 0 && selectedCount != totalCleanableCount {
                    Button {
                        let force = NSEvent.modifierFlags.contains(.option)
                        onCleanAll(force ? .force : .graceful)
                    } label: {
                        Text("Tout (\(totalCleanableCount))")
                            .font(.system(size: 11, weight: .medium))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                    }
                    .buttonStyle(.bordered)
                    .help("Fermer tout sauf les épinglées (⌥ + clic pour forcer)")
                }

                Button {
                    let force = NSEvent.modifierFlags.contains(.option)
                    if selectedCount > 0 {
                        onCleanSelected(force ? .force : .graceful)
                    } else {
                        onCleanAll(force ? .force : .graceful)
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 11, weight: .semibold))
                        Text(primaryButtonTitle)
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5)
                }
                .buttonStyle(.borderedProminent)
                .disabled(totalCleanableCount == 0)
                .help("Fermer proprement la sélection (⌥ + clic pour forcer)")
            }
        }
        .animation(.easeInOut(duration: 0.2), value: lastCleanResult)
    }

    private var primaryButtonTitle: String {
        if selectedCount > 0 {
            return selectedCount == totalCleanableCount
                ? "Tout clean (\(selectedCount))"
                : "Clean (\(selectedCount))"
        }
        return totalCleanableCount > 0 ? "Tout clean (\(totalCleanableCount))" : "Clean"
    }

    private func cleanResultBanner(_ result: CleanResult) -> some View {
        let hasErrorOnly = result.closedCount == 0 && !result.failures.isEmpty
        return HStack(spacing: 7) {
            Image(systemName: hasErrorOnly ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.system(size: 12))
                .foregroundStyle(hasErrorOnly ? .orange : .green)

            Text(hasErrorOnly ? (result.failures.first?.reason ?? "Échec") : result.summaryText)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)

            Spacer()

            Button(action: onDismissBanner) {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            (hasErrorOnly ? Color.orange : Color.green).opacity(0.12),
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
    }
}
