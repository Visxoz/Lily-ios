import SwiftUI
import YTMCore

enum JamQuestion: Equatable {
    case exit, lock
    case remove(JamMember)
}

/// Asks at the bottom of the sheet under the thumb, over a dimmed Jam
struct JamConfirmation: View {
    let title: LocalizedStringResource
    let note: LocalizedStringResource?
    let action: LocalizedStringResource
    let cancel: () -> Void
    let confirm: () -> Void
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.opacity(0.5)
                .ignoresSafeArea()
                .onTapGesture(perform: cancel)
                .accessibilityHidden(true)
            VStack(spacing: 18) {
                VStack(spacing: 6) {
                    JamHeading(title: title)
                        .lineLimit(3)
                    if let note {
                        Text(plain: note)
                            .font(.subheadline)
                            .foregroundStyle(theme.textSecondary)
                    }
                }
                .multilineTextAlignment(.center)
                JamActions(secondary: "Cancel", primary: action, tint: theme.error, alternative: cancel, perform: confirm)
            }
            .foregroundStyle(theme.text)
            .padding(20)
            .frame(maxWidth: 480)
            .glassEffect(.regular, in: .rect(cornerRadius: 32))
            .padding(.horizontal, 14)
            .padding(.bottom, 6)
            .transition(reduceMotion ? .opacity : .scale(scale: 0.9, anchor: .bottom).combined(with: .opacity))
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape, cancel)
        .transition(.opacity)
    }
}
