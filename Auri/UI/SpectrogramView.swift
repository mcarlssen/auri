import AppKit
import SwiftUI

struct SpectrogramView: View {
    /// A moment worth marking on the scrolling timeline (e.g. a detection).
    struct Marker: Identifiable {
        let id: UUID
        let timestamp: Date
        let label: String
        var isHighlighted: Bool = false
    }

    let snapshot: SpectrogramEngine.Snapshot?
    var markers: [Marker] = []
    /// Called when the picture becomes visible on screen, or stops being so.
    var onVisibilityChange: (Bool) -> Void = { _ in }

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            frequencyAxis
            VStack(alignment: .leading, spacing: 4) {
                spectrogramImage
                timeAxis
            }
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 260)
    }

    private var spectrogramImage: some View {
        SpectrogramImageHost(snapshot: snapshot, onVisibilityChange: onVisibilityChange)
            .frame(maxWidth: .infinity)
            .frame(height: 236)
            .clipped()
            .overlay { markerOverlay }
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(.white.opacity(0.08))
            }
    }

    /// Vertical ticks where detections happened; positions recompute with each
    /// published snapshot, so ticks scroll with the audio.
    @ViewBuilder
    private var markerOverlay: some View {
        if let snapshot, !markers.isEmpty {
            GeometryReader { proxy in
                let history = Double(snapshot.historySeconds)
                let now = Date()
                ForEach(markers) { marker in
                    let age = now.timeIntervalSince(marker.timestamp)
                    if age >= 0, age < history {
                        Rectangle()
                            .fill(.orange.opacity(marker.isHighlighted ? 1 : 0.85))
                            .frame(width: marker.isHighlighted ? 3 : 1.5, height: proxy.size.height)
                            .shadow(color: marker.isHighlighted ? .orange : .clear, radius: marker.isHighlighted ? 3 : 0)
                            .position(
                                x: proxy.size.width * (1 - age / history),
                                y: proxy.size.height / 2
                            )
                            .help(marker.label)
                    }
                }
            }
            .accessibilityHidden(true)
        }
    }

    private var frequencyAxis: some View {
        let labels = frequencyAxisLabels
        return VStack(alignment: .trailing, spacing: 0) {
            ForEach(Array(labels.enumerated()), id: \.offset) { index, label in
                if index > 0 {
                    Spacer()
                }
                axisLabel(label)
            }
        }
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.secondary)
        .frame(width: 36, height: 236)
    }

    private var frequencyAxisLabels: [String] {
        guard let snapshot else {
            return ["10k", "1k", "100", "20"]
        }

        let tickCount = 4
        let minF = snapshot.minFrequency
        let maxF = snapshot.maxFrequency

        return (0..<tickCount).map { index in
            let fraction = Float(tickCount - 1 - index) / Float(max(tickCount - 1, 1))
            let frequency = snapshot.frequencyScale.frequency(
                atPosition: fraction,
                minHz: minF,
                maxHz: maxF
            )
            return Self.formatFrequency(frequency)
        }
    }

    private var timeAxis: some View {
        let history = snapshot?.historySeconds ?? 5
        let mid = history / 2
        return HStack {
            axisLabel(String(format: "-%.0fs", history))
            Spacer()
            axisLabel(String(format: "-%.0fs", mid))
            Spacer()
            axisLabel("now")
        }
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.secondary)
    }

    private func axisLabel(_ text: String) -> some View {
        Text(text)
    }

    private static func formatFrequency(_ hz: Float) -> String {
        if hz >= 10_000 {
            return String(format: "%.0fk", hz / 1000)
        }
        if hz >= 1000 {
            let value = hz / 1000
            return value >= 10 ? String(format: "%.0fk", value) : String(format: "%.1fk", value)
        }
        return String(format: "%.0f", hz)
    }
}

private struct SpectrogramImageHost: NSViewRepresentable {
    let snapshot: SpectrogramEngine.Snapshot?
    let onVisibilityChange: (Bool) -> Void

    func makeNSView(context: Context) -> SpectrogramImageView {
        let view = SpectrogramImageView()
        view.onVisibilityChange = onVisibilityChange
        return view
    }

    func updateNSView(_ nsView: SpectrogramImageView, context: Context) {
        nsView.image = snapshot?.cgImage
    }
}

/// Hands each frame straight to the layer, so the GPU does the scaling. An
/// `NSImageView` redraws and rescales the picture on the CPU for every frame.
private final class SpectrogramImageView: NSView {
    var onVisibilityChange: (Bool) -> Void = { _ in }
    private var isShown = false

    var image: CGImage? {
        didSet { needsDisplay = true }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.contentsGravity = .resize
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.85).cgColor
        layer?.contents = image
    }

    // A minimized or fully covered window keeps its views, so `onDisappear`
    // never fires for it; only the window knows that nobody can see this.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self)
        if let window {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(reportVisibility),
                name: NSWindow.didChangeOcclusionStateNotification,
                object: window
            )
        }
        reportVisibility()
    }

    @objc private func reportVisibility() {
        let shown = window?.occlusionState.contains(.visible) ?? false
        guard shown != isShown else { return }
        isShown = shown
        onVisibilityChange(shown)
    }
}
