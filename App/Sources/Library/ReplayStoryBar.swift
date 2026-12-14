import SwiftUI
import UIKit

/// Segmented progress bar animated on the Core Animation render server with zero MainActor wakeups
struct ReplayStoryBar: View {
    let count: Int
    let page: Int
    /// Elapsed seconds on the active slide before the current run started
    let shown: TimeInterval
    /// Monotonic uptime when the current run started, keeping freshly mounted bars synced mid-slide
    let since: TimeInterval
    let running: Bool
    /// Bumped whenever the active slide starts or resumes its countdown
    let runToken: Int
    let duration: TimeInterval
    /// Adaptive ink colour for light and dark slides
    let ink: Color

    var body: some View {
        let clampedPage = min(max(page, 0), max(count - 1, 0))
        let track = ink.opacity(0.28)

        HStack(spacing: 4) {
            ForEach(0..<max(count, 0), id: \.self) { index in
                if index < clampedPage {
                    Capsule()
                        .fill(ink)
                        .transition(.identity)
                } else if index > clampedPage {
                    Capsule()
                        .fill(track)
                        .transition(.identity)
                } else {
                    ActiveSegment(
                        shown: shown,
                        since: since,
                        duration: duration,
                        running: running,
                        runToken: runToken,
                        fill: ink,
                        track: track
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .id(clampedPage)
                    .transition(.identity)
                }
            }
        }
        .frame(height: 2.5)
        // Strip inherited slide-change springs so completed and upcoming segments snap cleanly
        .transaction { $0.animation = nil }
        // Top-aligned so VoiceOver keeps a tall hit target without pushing the masthead down
        .frame(maxWidth: .infinity, minHeight: 24, alignment: .top)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Replay")
        .accessibilityValue("Page \(clampedPage + 1) of \(count)")
    }
}

/// Core Animation layer fill running linearly on the render server with zero sleeps or SwiftUI ticks
private struct ActiveSegment: UIViewRepresentable {
    let shown: TimeInterval
    let since: TimeInterval
    let duration: TimeInterval
    let running: Bool
    let runToken: Int
    let fill: Color
    let track: Color

    func makeUIView(context: Context) -> ProgressBarView {
        ProgressBarView()
    }

    func updateUIView(_ view: ProgressBarView, context: Context) {
        view.apply(
            shown: shown,
            since: since,
            duration: duration,
            running: running,
            runToken: runToken,
            fill: UIColor(fill),
            track: UIColor(track)
        )
    }

    static func dismantleUIView(_ view: ProgressBarView, coordinator: Void) {
        view.stop()
    }

    final class ProgressBarView: UIView {
        private struct RunState: Equatable {
            let running: Bool
            let runToken: Int
            let shown: TimeInterval
            let since: TimeInterval
            let duration: TimeInterval
        }

        private static let animationKey = "progress"

        private let fillLayer = CALayer()
        private var appliedRun: RunState?
        private var fillColour: UIColor?
        private var trackColour: UIColor?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            layer.masksToBounds = true
            layer.addSublayer(fillLayer)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { nil }

        override func layoutSubviews() {
            super.layoutSubviews()
            let isRTL = effectiveUserInterfaceLayoutDirection == .rightToLeft
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.cornerRadius = bounds.height / 2
            layer.backgroundColor = trackColour?.resolvedColor(with: traitCollection).cgColor
            fillLayer.backgroundColor = fillColour?.resolvedColor(with: traitCollection).cgColor
            fillLayer.anchorPoint = CGPoint(x: isRTL ? 1 : 0, y: 0.5)
            fillLayer.bounds = CGRect(origin: .zero, size: bounds.size)
            fillLayer.position = CGPoint(x: isRTL ? bounds.width : 0, y: bounds.midY)
            CATransaction.commit()
        }

        func apply(
            shown: TimeInterval,
            since: TimeInterval,
            duration: TimeInterval,
            running: Bool,
            runToken: Int,
            fill: UIColor,
            track: UIColor
        ) {
            fillColour = fill
            trackColour = track
            let next = RunState(running: running, runToken: runToken, shown: shown, since: since, duration: duration)

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }

            layer.backgroundColor = track.resolvedColor(with: traitCollection).cgColor
            fillLayer.backgroundColor = fill.resolvedColor(with: traitCollection).cgColor
            guard next != appliedRun else { return }
            appliedRun = next
            fillLayer.removeAnimation(forKey: Self.animationKey)

            let elapsed = running ? max(0, ProcessInfo.processInfo.systemUptime - since) : 0
            let effectiveShown = shown + elapsed
            let clampedStart = duration > 0 ? CGFloat(min(max(effectiveShown / duration, 0), 1)) : 0
            let remaining = duration > 0 ? max(0, duration - effectiveShown) : 0
            if running, remaining > 0 {
                fillLayer.isHidden = false
                // Pin the model layer to full so the bar never snaps back before the next slide mounts
                fillLayer.transform = CATransform3DIdentity
                let ramp = CABasicAnimation(keyPath: "transform.scale.x")
                ramp.fromValue = clampedStart
                ramp.toValue = CGFloat(1)
                ramp.duration = remaining
                ramp.timingFunction = CAMediaTimingFunction(name: .linear)
                // Slow seven-second bar moves a few pixels a second, so let ProMotion drop to low hertz
                ramp.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 24)
                fillLayer.add(ramp, forKey: Self.animationKey)
            } else {
                fillLayer.isHidden = clampedStart <= 0
                fillLayer.transform = CATransform3DMakeScale(clampedStart, 1, 1)
            }
        }

        func stop() {
            fillLayer.removeAnimation(forKey: Self.animationKey)
            appliedRun = nil
        }
    }
}
