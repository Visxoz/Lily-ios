import SwiftUI
import YTMCore

struct QualityBadge: View {
    let stream: ResolvedStream
    /// Drops the tier's label for a full row, the fill marks the tier instead
    var compact = false

    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var sweeps = 0

    private enum Tier {
        case plain, premium, lossless

        var tag: String? {
            switch self {
            case .plain: nil
            case .premium: "PREMIUM"
            case .lossless: "LOSSLESS"
            }
        }
    }

    // Lossless wins if a stream somehow claims both
    private var tier: Tier { stream.isLossless ? .lossless : stream.isPremium ? .premium : .plain }

    var body: some View {
        let tier = tier
        let fill = switch tier {
        case .plain: AnyShapeStyle(Color.clear)
        case .premium: AnyShapeStyle(theme.accent)
        case .lossless: AnyShapeStyle(theme.accentGradient)
        }
        let filled = tier != .plain && compact
        // A sweep each time a lossless stream shows, never with Reduce Motion or Increase Contrast as it dims the text
        let sheen = tier == .lossless && !reduceMotion && contrast != .increased ? stream.url : nil
        let shine = theme.onColour.opacity(0.45)
        HStack(spacing: 0) {
            if let tag = tier.tag, !compact {
                Text(verbatim: tag)
                    .scaledFont(10, weight: .heavy)
                    .foregroundStyle(theme.onColour)
                    .padding(.horizontal, 6)
                    .frame(maxHeight: .infinity)
                    .background(fill)
            }
            Text(stream.badge)
                .scaledFont(10, weight: .bold)
                .foregroundStyle(filled ? theme.onColour : tier == .plain ? theme.textSecondary : theme.text)
                .padding(.horizontal, 7)
        }
        .tracking(0.5)
        // Never ellipsised, the row picks the compact badge when this one won't fit
        .fixedSize(horizontal: true, vertical: false)
        .frame(height: 20)
        .background(compact ? fill : AnyShapeStyle(Color.clear))
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .overlay {
            RoundedRectangle(cornerRadius: 4)
                .strokeBorder(tier == .plain ? AnyShapeStyle(theme.ink.opacity(0.19)) : fill, lineWidth: 1)
        }
        .keyframeAnimator(initialValue: CGFloat(-0.5), trigger: sweeps) { badge, x in
            // Only drawn mid-sweep, so a resting badge has no extra layer
            badge.overlay {
                if x > -0.5, x < 1.5 {
                    LinearGradient(
                        colors: [.clear, shine, .clear],
                        startPoint: UnitPoint(x: x - 0.25, y: 0),
                        endPoint: UnitPoint(x: x + 0.25, y: 1)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                    .allowsHitTesting(false)
                }
            }
        } keyframes: { _ in
            KeyframeTrack {
                MoveKeyframe(CGFloat(-0.5))
                CubicKeyframe(CGFloat(1.5), duration: 0.9)
            }
        }
        .task(id: sheen) {
            if sheen != nil { sweeps += 1 }
        }
        // So a compact badge still reads as its tier
        .accessibilityElement()
        .accessibilityLabel(spokenLabel)
    }

    private var spokenLabel: String {
        switch tier {
        case .plain: stream.badge
        case .premium: String(localized: "Premium, \(stream.badge)")
        case .lossless: String(localized: "Lossless, \(stream.badge)")
        }
    }
}
