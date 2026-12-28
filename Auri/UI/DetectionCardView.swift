import SwiftUI

/// Looks like a small `.bordered` button, but is drawn by SwiftUI. `.bordered` makes
/// an `NSButton`, and AppKit never frees its observation records after the card goes
/// away. With seven buttons on a card that comes and goes with the birds, that's a leak.
private struct CardButtonStyle: ButtonStyle {
    var tint: Color?
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(tint ?? .primary)
            .padding(.horizontal, 6)
            .background(
                (tint ?? .primary).opacity(configuration.isPressed ? 0.25 : 0.1),
                in: RoundedRectangle(cornerRadius: 5)
            )
            .contentShape(Rectangle())
            .opacity(isEnabled ? 1 : 0.4)
    }
}

struct DetectionCardView: View {
    enum TimeDisplay {
        case relative
        case absolute
    }

    let group: DetectionGroup
    let lifetimeCount: Int?
    let isIgnored: Bool
    let timeDisplay: TimeDisplay
    let onIgnore: () -> Void
    let onDelete: () -> Void
    let onSubmit: () -> Void
    let onOpenInfo: () -> Void
    let hasClip: Bool
    let isPlayingClip: Bool
    let onToggleClip: () -> Void
    let onHoverChanged: (Bool) -> Void
    let onConfirm: () -> Void
    let onReject: () -> Void

    @State private var isHovering = false

    /// The card renders the newest member; confidence reflects the whole run.
    private var detection: BirdDetection { group.representative }

    /// Grouped card for a run of consecutive same-species detections.
    init(
        group: DetectionGroup,
        lifetimeCount: Int? = nil,
        isIgnored: Bool,
        timeDisplay: TimeDisplay = .relative,
        hasClip: Bool = false,
        isPlayingClip: Bool = false,
        onIgnore: @escaping () -> Void,
        onDelete: @escaping () -> Void,
        onSubmit: @escaping () -> Void,
        onOpenInfo: @escaping () -> Void = {},
        onToggleClip: @escaping () -> Void = {},
        onHoverChanged: @escaping (Bool) -> Void = { _ in },
        onConfirm: @escaping () -> Void = {},
        onReject: @escaping () -> Void = {}
    ) {
        self.group = group
        self.lifetimeCount = lifetimeCount
        self.isIgnored = isIgnored
        self.timeDisplay = timeDisplay
        self.hasClip = hasClip
        self.isPlayingClip = isPlayingClip
        self.onIgnore = onIgnore
        self.onDelete = onDelete
        self.onSubmit = onSubmit
        self.onOpenInfo = onOpenInfo
        self.onToggleClip = onToggleClip
        self.onHoverChanged = onHoverChanged
        self.onConfirm = onConfirm
        self.onReject = onReject
    }

    /// Single-detection card (History, file analysis) — wraps one detection.
    init(
        detection: BirdDetection,
        lifetimeCount: Int? = nil,
        isIgnored: Bool,
        timeDisplay: TimeDisplay = .relative,
        hasClip: Bool = false,
        isPlayingClip: Bool = false,
        onIgnore: @escaping () -> Void,
        onDelete: @escaping () -> Void,
        onSubmit: @escaping () -> Void,
        onOpenInfo: @escaping () -> Void = {},
        onToggleClip: @escaping () -> Void = {},
        onHoverChanged: @escaping (Bool) -> Void = { _ in },
        onConfirm: @escaping () -> Void = {},
        onReject: @escaping () -> Void = {}
    ) {
        self.init(
            group: DetectionGroup(detections: [detection]),
            lifetimeCount: lifetimeCount,
            isIgnored: isIgnored,
            timeDisplay: timeDisplay,
            hasClip: hasClip,
            isPlayingClip: isPlayingClip,
            onIgnore: onIgnore,
            onDelete: onDelete,
            onSubmit: onSubmit,
            onOpenInfo: onOpenInfo,
            onToggleClip: onToggleClip,
            onHoverChanged: onHoverChanged,
            onConfirm: onConfirm,
            onReject: onReject
        )
    }

    /// Rejected cards drop their rarity coloring for a muted `.secondary` stripe,
    /// signaling "not that bird" at a glance.
    private var stripeColor: Color {
        if group.verification == .rejected { return .secondary }
        return detection.rarity?.level == .unusual ? .orange : .green
    }

    private var isRejected: Bool { group.verification == .rejected }

    private var isUnusual: Bool {
        detection.rarity?.level == .unusual
    }

    /// A plain-language trust band for the confidence score, so a birder can
    /// judge a hit without interpreting a bare percentage.
    private var confidenceBand: (label: String, color: Color) {
        switch group.peakConfidence {
        case ..<0.5: return ("Tentative", .orange)
        case ..<0.75: return ("Probable", .secondary)
        default: return ("Confident", .green)
        }
    }

    /// True when this is the only time the species appears in history.
    private var isFirstEver: Bool { lifetimeCount == 1 }

    /// Shows expected-vs-unusual for the area when location filtering has data.
    @ViewBuilder
    private var rarityBadge: some View {
        if let rarity = detection.rarity {
            switch rarity.level {
            case .unusual:
                Text(rarity.displayLabel)
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(.orange.opacity(0.2), in: Capsule())
                    .foregroundStyle(.orange)
            case .expected:
                Text("Common here")
                    .font(.caption2.weight(.medium))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(.green.opacity(0.15), in: Capsule())
                    .foregroundStyle(.secondary)
            case .unknown:
                EmptyView()
            }
        }
    }

    /// Confirmed/rejected status chip shown beside the confidence band. Nothing
    /// for unverified detections, so the row is unchanged from today.
    @ViewBuilder
    private var verificationChip: some View {
        switch group.verification {
        case .confirmed:
            HStack(spacing: 3) {
                Image(systemName: "checkmark.seal.fill")
                Text("Verified")
            }
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(.green.opacity(0.18), in: Capsule())
            .foregroundStyle(.green)
        case .rejected:
            Text("Rejected")
                .font(.caption2.weight(.medium))
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Color.secondary.opacity(0.18), in: Capsule())
                .foregroundStyle(.secondary)
        case .unverified:
            EmptyView()
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline) {
                Text(detection.birdName)
                    .font(.headline)
                if group.count > 1 {
                    Text("×\(group.count)")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(stripeColor.opacity(0.2), in: Capsule())
                        .foregroundStyle(stripeColor)
                        .help("\(group.count) detections in this run")
                }
                Spacer(minLength: 8)
                timeLabel
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .opacity(isHovering ? 0 : 1)
            }

            Text(detection.scientificName)
                .font(.subheadline.italic())
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                if hasClip {
                    Button(action: onToggleClip) {
                        Image(systemName: isPlayingClip ? "stop.fill" : "play.fill")
                            .font(.system(size: 10))
                            .frame(width: 20, height: 18)
                    }
                    .buttonStyle(CardButtonStyle())
                    .help(isPlayingClip ? "Stop" : "Play the audio that triggered this detection")
                    .accessibilityLabel(isPlayingClip ? "Stop clip" : "Play detection clip")
                }
                confidenceBar
                Text(String(format: "%.0f%%", group.peakConfidence * 100))
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(confidenceBand.color)
                    .help(group.count > 1 ? "Peak confidence across \(group.count) detections" : "Confidence")
                Text(confidenceBand.label)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(confidenceBand.color)

                verificationChip

                if isFirstEver {
                    Text("★ First")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(.blue.opacity(0.18), in: Capsule())
                        .foregroundStyle(.blue)
                        .help("First time you've recorded this species")
                } else if let lifetimeCount, lifetimeCount > 1 {
                    Text("\(lifetimeCount) lifetime")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                rarityBadge

                Spacer()
            }
            .padding(.top, 2)
        }
        // Dim only the card's content when rejected; the leading stripe, hover
        // actions, and background stay crisp so the un-reject control is legible.
        .opacity(isRejected ? 0.55 : 1)
        .padding(.vertical, 10)
        .padding(.leading, 14)
        .padding(.trailing, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
        .overlay(alignment: .leading) {
            UnevenRoundedRectangle(topLeadingRadius: 10, bottomLeadingRadius: 10)
                .fill(stripeColor)
                .frame(width: 4)
        }
        .overlay(alignment: .topTrailing) {
            hoverActions
                .padding(.top, 7)
                .padding(.trailing, 8)
                .opacity(isHovering ? 1 : 0)
        }
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovering = hovering
            }
            onHoverChanged(hovering)
        }
        .contextMenu {
            Button(group.verification == .confirmed ? "Confirmed ✓" : "Confirm", action: onConfirm)
            Button(group.verification == .rejected ? "Rejected ✕" : "Reject", action: onReject)
            Divider()
            Button("View on eBird", action: onOpenInfo)
            Button("Submit to eBird", action: onSubmit)
            Button("Mute species", action: onIgnore)
                .disabled(isIgnored)
            Divider()
            Button("Delete", role: .destructive, action: onDelete)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilitySummary)
        .accessibilityAction(named: "Confirm", onConfirm)
        .accessibilityAction(named: "Reject", onReject)
        .accessibilityAction(named: "View on eBird", onOpenInfo)
        .accessibilityAction(named: "Submit to eBird", onSubmit)
        .accessibilityAction(named: "Mute species", onIgnore)
        .accessibilityAction(named: "Delete", onDelete)
    }

    @ViewBuilder
    private var timeLabel: some View {
        if detection.source == .file, let offset = detection.audioOffsetSeconds {
            Text("File @ \(Self.formatOffset(offset))")
        } else {
            switch timeDisplay {
            case .relative:
                // Auto-updating relative time ("2 min ago") for the live feed.
                Text(detection.timestamp, style: .relative) + Text(" ago")
            case .absolute:
                Text(detection.timestamp.formatted(date: .abbreviated, time: .shortened))
            }
        }
    }

    private var confidenceBar: some View {
        Capsule()
            .fill(.quaternary)
            .frame(width: 110, height: 4)
            .overlay(alignment: .leading) {
                Capsule()
                    .fill(stripeColor)
                    .frame(width: 110 * min(1, max(0, group.peakConfidence)))
            }
            .accessibilityHidden(true)
    }

    private var hoverActions: some View {
        HStack(spacing: 5) {
            cardActionButton(
                systemImage: "checkmark",
                help: "Confirm — I heard this bird",
                isActive: group.verification == .confirmed,
                activeTint: .green,
                action: onConfirm
            )
            cardActionButton(
                systemImage: "xmark",
                help: "Reject — not this bird",
                isActive: group.verification == .rejected,
                activeTint: .secondary,
                action: onReject
            )
            cardActionButton(
                systemImage: "info.circle",
                help: "View \(detection.birdName) on eBird",
                action: onOpenInfo
            )
            cardActionButton(
                systemImage: "speaker.slash",
                help: "Mute species",
                action: onIgnore
            )
            .disabled(isIgnored)
            cardActionButton(
                systemImage: "arrow.up.forward.app",
                help: "Submit to eBird",
                action: onSubmit
            )
            cardActionButton(
                systemImage: "trash",
                help: "Delete",
                role: .destructive,
                action: onDelete
            )
        }
    }

    private func cardActionButton(
        systemImage: String,
        help: String,
        role: ButtonRole? = nil,
        isActive: Bool = false,
        activeTint: Color? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(role: role, action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 11))
                .frame(width: 24, height: 20)
        }
        // Tint the button while its state is active so the toggle (click again to
        // clear) is discoverable; inactive buttons keep the default appearance.
        .buttonStyle(CardButtonStyle(tint: isActive ? activeTint : nil))
        .help(help)
        .accessibilityLabel(help)
    }

    private var accessibilitySummary: String {
        var parts = [
            detection.birdName,
            String(format: "%.0f percent confidence", group.peakConfidence * 100)
        ]
        switch group.verification {
        case .confirmed: parts.append("confirmed")
        case .rejected: parts.append("rejected")
        case .unverified: break
        }
        if group.count > 1 {
            parts.append("\(group.count) detections")
        }
        if let rarity = detection.rarity, rarity.level == .unusual {
            parts.append("unusual for your area")
        }
        return parts.joined(separator: ", ")
    }

    private static func formatOffset(_ seconds: Double) -> String {
        let minutes = Int(seconds) / 60
        let secs = Int(seconds) % 60
        return String(format: "%d:%02d", minutes, secs)
    }
}
