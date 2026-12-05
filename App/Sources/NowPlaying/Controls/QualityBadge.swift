import SwiftUI
import YTMCore

struct QualityBadge: View {
    let stream: ResolvedStream
    /// Drops the Premium label for a full row, the fill marks Premium instead
    var compact = false

    @Environment(\.theme) private var theme

    var body: some View {
        let filled = stream.isPremium && compact
        HStack(spacing: 0) {
            if stream.isPremium, !compact {
                Text(verbatim: "PREMIUM")
                    .scaledFont(10, weight: .heavy)
                    .foregroundStyle(theme.onColour)
                    .padding(.horizontal, 6)
                    .frame(maxHeight: .infinity)
                    .background(theme.accent)
            }
            Text(stream.badge)
                .scaledFont(10, weight: .bold)
                .foregroundStyle(filled ? theme.onColour : stream.isPremium ? theme.text : theme.textSecondary)
                .padding(.horizontal, 7)
        }
        .tracking(0.5)
        .frame(height: 20)
        .background(filled ? theme.accent : .clear)
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .overlay {
            RoundedRectangle(cornerRadius: 4)
                .strokeBorder(stream.isPremium ? theme.accent : theme.ink.opacity(0.19), lineWidth: 1)
        }
        // So a compact badge still reads as Premium
        .accessibilityElement()
        .accessibilityLabel(stream.isPremium ? String(localized: "Premium, \(stream.badge)") : stream.badge)
    }
}
