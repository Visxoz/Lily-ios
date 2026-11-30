import SwiftUI
import YTMCore

struct BlockedArtistsScreen: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        SettingScreen(title: "Blocked artists") {
            if app.blocked.isEmpty {
                Text("No artists blocked.")
                    .settingNote()
            }
            ForEach(app.blocked, id: \.self) { artist in
                SettingRow(label: artist.name) {
                    // No toast, it would sit behind Settings and the row going is enough
                    PillButton(title: "Unblock", small: true) { app.settings.value.blockedArtists.removeAll(where: artist.matches) }
                        .accessibilityLabel("Unblock \(artist.name)")
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .background(theme.menu)
        .navigationTitle("Blocked artists")
    }
}
