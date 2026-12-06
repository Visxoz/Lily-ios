import SwiftUI
import YTMCore

struct BlockedArtistsScreen: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        SettingScreen(title: "Blocked") {
            SettingSection(title: "Artists") {
                if app.blocked.isEmpty {
                    Text("No artists blocked.")
                        .settingNote()
                }
                ForEach(app.blocked, id: \.self) { artist in
                    SettingRow(label: "\(artist.name)") {
                        // No toast, the row going is enough
                        PillButton(title: "Unblock", small: true) { app.settings.value.blockedArtists.removeAll(where: artist.matches) }
                            .accessibilityLabel("Unblock \(artist.name)")
                    }
                }
            }
            SettingSection(title: "Songs") {
                if app.blockedSongs.isEmpty {
                    Text("No songs blocked.")
                        .settingNote()
                }
                ForEach(app.blockedSongs) { song in
                    SettingRow(label: "\(song.title)", detail: "\(song.subtitle)") {
                        PillButton(title: "Unblock", small: true) { app.settings.value.blockedSongs.removeAll(where: song.matches) }
                            .accessibilityLabel("Unblock \(song.title)")
                    }
                }
            }
        }
    }
}
