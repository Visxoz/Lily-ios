import SwiftUI
import YTMPlayback

/// The sleep timer for any length from a minute to 12 hours
struct SleepTimerSheet: View {
    private static let longest = 12 * 60

    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    @State private var hours = 1
    @State private var minutes = 0
    /// The sheet's height around its content, nav bar and safe areas included
    @State private var height: CGFloat?

    var body: some View {
        let total = hours * 60 + minutes
        NavigationStack {
            VStack(spacing: 24) {
                HStack(spacing: 0) {
                    wheel("Hours", $hours, 0...Self.longest / 60) { "\($0) hr" }
                    wheel("Minutes", $minutes, 0...59) { "\($0) min" }
                }
                PillButton(title: "Start", primary: true) {
                    dismiss()
                    app.player.setSleepTimer(.at(.now.addingTimeInterval(Double(total) * 60)))
                }
                .disabled(!(1...Self.longest).contains(total))
            }
            .padding([.horizontal, .bottom], 24)
            .frame(maxWidth: .infinity)
            .onGeometryChange(for: CGFloat.self) { proxy in
                ceil(proxy.size.height + proxy.safeAreaInsets.top)
            } action: {
                height = $0
            }
            .sheetChrome("Sleep timer", dismiss: dismiss, theme: theme)
        }
        // Fits its content, so big text never clips Start
        .presentationDetents([height.map(PresentationDetent.height) ?? .medium])
    }

    /// Clipped, or side by side wheels catch each other's swipes
    private func wheel(
        _ label: LocalizedStringResource, _ selection: Binding<Int>, _ values: ClosedRange<Int>,
        name: @escaping (Int) -> LocalizedStringResource
    ) -> some View {
        Picker(selection: selection) {
            ForEach(values, id: \.self) { Text(plain: name($0)).foregroundStyle(theme.text).tag($0) }
        } label: {
            Text(plain: label)
        }
        .pickerStyle(.wheel)
        // Two rows either side, as more leaves blank rows above a low pick
        .frame(maxWidth: .infinity)
        .frame(height: 150)
        .clipped()
    }
}
