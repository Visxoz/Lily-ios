import SwiftUI

struct Toast: Equatable {
    let id: Int
    let message: String
    /// Shows an Undo button that runs this
    let undo: (() -> Void)?

    /// By `id` alone, unique to each toast
    nonisolated static func == (a: Toast, b: Toast) -> Bool {
        a.id == b.id
    }
}

struct ToastView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme

    var body: some View {
        ZStack {
            if let toast = app.toast {
                HStack(spacing: 12) {
                    // A petal of the icon's gradient.
                    RoundedRectangle(cornerRadius: 2).fill(Theme.lilyGradient).frame(width: 4)
                    Text(toast.message)
                        .scaledFont(14, weight: .semibold)
                        .foregroundStyle(theme.text)
                    if toast.undo != nil {
                        Button { app.closeToast(undoing: true) } label: {
                            Text("Undo")
                                .scaledFont(14, weight: .bold)
                                .foregroundStyle(theme.accent)
                                // Inside the label and past the padding, so the tap needn't land on the word
                                .contentShape(Rectangle().inset(by: -12))
                        }
                        .buttonStyle(PressScale(scale: 0.95))
                    }
                }
                // Keeps the petal as tall as the text rather than the screen.
                .fixedSize(horizontal: false, vertical: true)
                .padding(12)
                .padding(.trailing, 6)
                .background {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(theme.menu)
                        .strokeBorder(theme.divider)
                        .shadow(color: theme.shadow, radius: 12, y: 8)
                }
                .frame(maxWidth: 480)
                .padding(.horizontal, 32)
                .padding(.bottom, 16)
                .id(toast.id)
                .transition(.opacity.combined(with: .offset(y: 16)))
            }
        }
        .animation(Theme.normal, value: app.toast)
        // Only a toast with Undo takes taps, others let them through to the page
        .allowsHitTesting(app.toast?.undo != nil)
    }
}
