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
}
