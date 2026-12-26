import SwiftUI

extension View {
    /// The app's scheme and type cap on a sheet's content, as each modal takes the system's afresh
    func sheetTheme(_ theme: Theme) -> some View {
        preferredColorScheme(theme.colorScheme).cappedTypeSize()
    }

    /// A sheet's menu background, inline title and close button, closing through the sheet's own dismiss
    func sheetChrome(_ title: LocalizedStringResource, dismiss: DismissAction, theme: Theme) -> some View {
        background(theme.menu)
            .navigationTitle(Text(title))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .close) { dismiss() }
                        .tint(theme.text)
                }
            }
    }

    /// The whole of a sheet as tall as its content, in the sheet's chrome
    func fittedSheet(_ title: LocalizedStringResource) -> some View {
        modifier(FittedSheet(title: title))
    }
}

private struct FittedSheet: ViewModifier {
    let title: LocalizedStringResource

    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    /// The sheet's height around its content, nav bar and safe areas included
    @State private var height: CGFloat?

    func body(content: Content) -> some View {
        NavigationStack {
            content
                .onGeometryChange(for: CGFloat.self) { proxy in
                    ceil(proxy.size.height + proxy.safeAreaInsets.top)
                } action: {
                    height = $0
                }
                .sheetChrome(title, dismiss: dismiss, theme: theme)
        }
        // Fits its content, so big text never clips the end of it
        .presentationDetents([height.map(PresentationDetent.height) ?? .medium])
    }
}
