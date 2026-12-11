import SwiftUI
import YTMCore

struct HiddenFromSpeedDialScreen: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let hidden = app.hiddenTiles
        SettingScreen(title: "Hidden from Speed dial") {
            SettingSection(title: "Speed dial") {
                if hidden.isEmpty {
                    Text("Nothing hidden from Speed dial.")
                        .settingNote()
                }
                ForEach(hidden) { card in
                    SettingRow(label: "\(card.title)", detail: "\(card.subtitle)") {
                        // No toast, the row going is enough
                        PillButton(title: "Restore", small: true) { app.restoreToSpeedDial(card) }
                            .accessibilityLabel("Restore \(card.title)")
                    }
                }
            }
        }
    }
}
