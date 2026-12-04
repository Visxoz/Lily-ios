import SwiftUI

extension View {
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
