import SwiftUI
import WattMacCore

struct AdviceListView: View {
    let recommended: [PowerAdviceItem]
    let optional: [PowerAdviceItem]
    let optimized: [PowerAdviceItem]
    let applyingIDs: Set<String>
    let onApply: (PowerAdviceItem) -> Void
    let onUndo: (PowerAdviceItem) -> Void

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                if !recommended.isEmpty {
                    sectionHeader("RECOMMANDÉS MAINTENANT", count: recommended.count)
                    ForEach(recommended) { item in
                        adviceCard(item, accent: accentColor(for: item.kind))
                    }
                } else {
                    allGoodCard
                }

                if !optional.isEmpty {
                    sectionHeader("OPTIONNELS", count: optional.count)
                        .padding(.top, 4)
                    ForEach(optional) { item in
                        adviceCard(item, accent: .secondary)
                    }
                }

                if !optimized.isEmpty {
                    sectionHeader("DÉJÀ OPTIMISÉ", count: optimized.count)
                        .padding(.top, 4)
                    ForEach(optimized) { item in
                        optimizedRow(item)
                    }
                }
            }
            .padding(.vertical, 2)
            .padding(.trailing, 12)
        }
        .scrollIndicators(.automatic)
    }

    private func sectionHeader(_ title: String, count: Int) -> some View {
        HStack(spacing: 5) {
            Text(title)
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(.secondary)
                .tracking(0.5)
            Text("(\(count))")
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 2)
    }

    private func adviceCard(_ item: PowerAdviceItem, accent: Color) -> some View {
        let isBusy = applyingIDs.contains(item.id)

        return HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(accent.opacity(0.14))
                Image(systemName: item.symbolName)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(accent)
            }
            .frame(width: 30, height: 30)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(item.title)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)

                    if let savings = item.formattedSavings {
                        Text(savings)
                            .font(.system(size: 9.5, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(.green)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(.green.opacity(0.13), in: Capsule())
                    }
                }

                Text(item.subtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Spacer(minLength: 4)

            if item.kind == .usbPeripheral {
                Text(item.actionLabel)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(accent)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(accent.opacity(0.12), in: Capsule())
            } else {
                Button {
                    onApply(item)
                } label: {
                    if isBusy {
                        ProgressView()
                            .controlSize(.small)
                            .frame(minWidth: 52)
                    } else {
                        HStack(spacing: 4) {
                            if item.kind == .lowPowerMode {
                                Image(systemName: "touchid")
                                    .font(.system(size: 10, weight: .semibold))
                            }
                            Text(item.actionLabel)
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                    }
                }
                .buttonStyle(.bordered)
                .tint(item.status == .recommended ? accent : nil)
                .disabled(isBusy)
            }
        }
        .padding(9)
        .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(.primary.opacity(0.06), lineWidth: 1)
        )
    }

    private func optimizedRow(_ item: PowerAdviceItem) -> some View {
        let isBusy = applyingIDs.contains(item.id)

        return HStack(spacing: 9) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 13))
                .foregroundStyle(.green.opacity(0.85))

            VStack(alignment: .leading, spacing: 1) {
                Text(item.title)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(item.subtitle)
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            if let undoLabel = item.undoLabel {
                Button {
                    onUndo(item)
                } label: {
                    Text(undoLabel)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .disabled(isBusy)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var allGoodCard: some View {
        HStack(spacing: 10) {
            Image(systemName: "leaf.circle.fill")
                .font(.system(size: 22))
                .foregroundStyle(.green)

            VStack(alignment: .leading, spacing: 2) {
                Text("Réglages déjà optimisés")
                    .font(.system(size: 12.5, weight: .semibold))
                Text("Aucun réglage énergivore détecté sur ton Mac en ce moment.")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(11)
        .background(.green.opacity(0.09), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func accentColor(for kind: AdviceKind) -> Color {
        switch kind {
        case .displayBrightness: return .orange
        case .bluetooth: return .blue
        case .wifi: return .indigo
        case .lowPowerMode: return .green
        case .darkMode: return .purple
        case .sleepPreventers: return .orange
        case .backgroundDrain: return .orange
        case .usbPeripheral: return .purple
        }
    }
}
