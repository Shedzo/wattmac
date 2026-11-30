import AppKit
import SwiftUI
import WattMacCore

struct ProcessRowView: View {
    let item: AppEnergyItem
    let displayWatts: Double
    let icon: NSImage?
    let showKindBadge: Bool
    let percentPerMinute: Double?
    let gainMinutes: Int?
    let isChecked: Bool
    let isPinned: Bool
    let isFrozen: Bool
    let onToggleCheck: () -> Void
    let onTogglePin: () -> Void
    let onToggleFreeze: () -> Void
    let onQuit: (TerminationMode) -> Void

    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 9) {
            // Selection checkbox / pinned lock / frozen snowflake
            Button {
                if isFrozen {
                    onToggleFreeze()
                } else if isPinned {
                    onTogglePin()
                } else {
                    onToggleCheck()
                }
            } label: {
                if isFrozen {
                    Image(systemName: "snowflake")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.cyan)
                        .frame(width: 18, height: 18)
                } else if isPinned {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.blue)
                        .frame(width: 18, height: 18)
                } else {
                    Image(systemName: isChecked ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(isChecked ? Color.accentColor : Color.secondary.opacity(0.55))
                        .frame(width: 18, height: 18)
                }
            }
            .buttonStyle(.plain)
            .help(
                isFrozen
                    ? "Gelée (cliquer pour reprendre)"
                    : (isPinned ? "Épinglée (cliquer pour déverrouiller)" : (isChecked ? "Sera fermée au clean" : "Garder"))
            )

            // Native app icon or process glyph
            iconView
                .frame(width: 26, height: 26)
                .opacity(isFrozen ? 0.52 : 1.0)

            // Name + badges + metrics subtitle
            VStack(alignment: .leading, spacing: 2.5) {
                HStack(spacing: 5) {
                    Text(item.displayName)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(isFrozen ? .secondary : .primary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if isFrozen {
                        Text("Gelée")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(.cyan)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(.cyan.opacity(0.15), in: Capsule())
                    } else if showKindBadge && item.kind == .background {
                        Text("Fond")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 4.5)
                            .padding(.vertical, 1)
                            .background(.orange.opacity(0.14), in: Capsule())
                    }

                    if item.processCount > 1 {
                        Text("\(item.processCount)")
                            .font(.system(size: 9.5, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 4.5)
                            .padding(.vertical, 1)
                            .background(.primary.opacity(0.07), in: Capsule())
                            .help("\(item.processCount) processus regroupés")
                    }

                    if item.preventsSleep && !isFrozen {
                        Image(systemName: "moon.zzz.fill")
                            .font(.system(size: 9.5))
                            .foregroundStyle(.orange)
                            .help("Empêche la mise en veille du Mac")
                    }
                }

                HStack(spacing: 4.5) {
                    if isFrozen {
                        Text("En pause · CPU 0% · RAM \(item.formattedMemory)")
                            .foregroundStyle(.cyan.opacity(0.9))
                    } else {
                        Text("CPU \(item.formattedCPU)")
                            .help("Utilisation processeur actuelle (100% = 1 cœur complet)")
                        Text("·")
                        Text("RAM \(item.formattedMemory)")
                            .help("Mémoire vive (RAM) occupée par l’app et ses sous-processus")
                        if item.wakeupsPerSec >= 80 {
                            Text("·")
                            Text("\(Int(item.wakeupsPerSec)) réveils/s")
                                .foregroundStyle(.orange)
                                .help("Réveils processeur par seconde : empêche la puce d’entrer en micro-veille")
                        }
                        if let mins = gainMinutes, mins >= 2 {
                            Text("·")
                            Text(BatterySnapshot.formatGain(minutes: mins))
                                .foregroundStyle(.green)
                                .fontWeight(.medium)
                                .help("Autonomie estimée gagnée en fermant ou gelant cette app")
                        }
                    }
                }
                .font(.system(size: 10))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }

            Spacer(minLength: 4)

            // Right side: Resume button when frozen, OR hover quick-actions beside ALWAYS-VISIBLE consumption!
            if isFrozen {
                HStack(spacing: 4) {
                    Button(action: onToggleFreeze) {
                        HStack(spacing: 3) {
                            Image(systemName: "play.fill")
                                .font(.system(size: 8.5))
                            Text("Reprendre")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundStyle(.cyan)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .background(.cyan.opacity(0.15), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help("Réveiller l’application exactement où tu l’avais laissée")

                    if isHovering {
                        Button {
                            let force = NSEvent.modifierFlags.contains(.option)
                            onQuit(force ? .force : .graceful)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.red)
                                .frame(width: 21, height: 21)
                                .background(.red.opacity(0.13), in: RoundedRectangle(cornerRadius: 6))
                        }
                        .buttonStyle(.plain)
                        .help("Fermer")
                    }
                }
                .layoutPriority(1)
            } else {
                HStack(spacing: 6) {
                    if isHovering {
                        HStack(spacing: 3) {
                            Button(action: onToggleFreeze) {
                                Image(systemName: "snowflake")
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(.cyan)
                                    .frame(width: 20, height: 20)
                                    .background(.cyan.opacity(0.13), in: RoundedRectangle(cornerRadius: 5.5))
                            }
                            .buttonStyle(.plain)
                            .help("Geler (0% CPU sans fermer ni perdre tes onglets)")

                            Button(action: onTogglePin) {
                                Image(systemName: isPinned ? "pin.slash.fill" : "pin")
                                    .font(.system(size: 9.5, weight: .medium))
                                    .foregroundStyle(isPinned ? .blue : .secondary)
                                    .frame(width: 20, height: 20)
                                    .background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 5.5))
                            }
                            .buttonStyle(.plain)
                            .help(isPinned ? "Retirer de la liste protégée" : "Toujours garder")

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
                        HStack(spacing: 4) {
                            Circle()
                                .fill(WattTheme.color(for: item.impactLevel))
                                .frame(width: 6, height: 6)

                            Text(primaryMetricText)
                                .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                                .contentTransition(.numericText(value: displayWatts))
                                .animation(.smooth(duration: 0.45), value: primaryMetricText)
                                .foregroundStyle(item.impactLevel == .high ? .primary : .secondary)
                        }

                        Text(formattedDisplayWatts)
                            .font(.system(size: 10, weight: .medium))
                            .monospacedDigit()
                            .contentTransition(.numericText(value: displayWatts))
                            .animation(.smooth(duration: 0.45), value: formattedDisplayWatts)
                            .foregroundStyle(.tertiary)
                    }
                    .frame(minWidth: 64, alignment: .trailing)
                    .help(metricTooltip)
                }
                .layoutPriority(1)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6.5)
        .background(
            RoundedRectangle(cornerRadius: WattTheme.rowRadius, style: .continuous)
                .fill(isFrozen ? Color.cyan.opacity(0.05) : (isHovering ? Color.primary.opacity(0.055) : Color.clear))
        )
        .contentShape(Rectangle())
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.12)) {
                isHovering = hovering
            }
        }
        .contextMenu {
            Button(isFrozen ? "Reprendre (Réveiller)" : "Geler (0% CPU sans fermer)") {
                onToggleFreeze()
            }
            Divider()
            Button("Fermer proprement") {
                onQuit(.graceful)
            }
            Button("Forcer à quitter", role: .destructive) {
                onQuit(.force)
            }
            Divider()
            Button(isPinned ? "Retirer de « Toujours garder »" : "Toujours garder (Whitelist)") {
                onTogglePin()
            }
        }
    }

    private var formattedDisplayWatts: String {
        if displayWatts < 0.05 {
            return "<0.1 W"
        }
        return String(format: "%.1f W", displayWatts)
    }

    private var primaryMetricText: String {
        if let ppm = percentPerMinute {
            return BatterySnapshot.formatPercentPerMinute(ppm)
        }
        return item.formattedPercentOfTotal
    }

    private var metricTooltip: String {
        if let ppm = percentPerMinute {
            let pph = BatterySnapshot.formatPercentPerHour(ppm * 60.0)
            return "\(BatterySnapshot.formatPercentPerMinute(ppm)) (≈ \(pph)) · \(formattedDisplayWatts) · \(item.formattedPercentOfTotal) de la conso totale"
        }
        return "\(formattedDisplayWatts) · \(item.formattedPercentOfTotal) de la conso totale"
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
                    .fill(item.kind == .background ? Color.orange.opacity(0.12) : Color.primary.opacity(0.07))
                Image(systemName: item.kind == .application ? "app.fill" : "gearshape.2.fill")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(item.kind == .background ? .orange : .secondary)
            }
        }
    }
}
