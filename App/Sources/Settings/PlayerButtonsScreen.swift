import SwiftUI
import YTMCore

struct PlayerButtonsScreen: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let buttons = app.settings.value.playerButtons
        let full = buttons.count == Settings.maxPlayerButtons
        SettingScreen(title: "Player buttons") {
            Text("Up to \(Settings.maxPlayerButtons) buttons fit on the player. The rest, bar AirPlay, are in its More menu.")
                .settingNote()
            ForEach(PlayerAction.allCases, id: \.self) { action in
                let on = buttons.contains(action)
                ToggleRow(
                    label: action.name,
                    detail: action == .airPlay ? "Off, it is in Control Centre alone, as a menu can't hold it." : "",
                    isOn: Binding { on } set: { _ in app.settings.value.togglePlayerButton(action) }
                )
                .disabled(full && !on)
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .background(theme.menu)
        .navigationTitle("Player buttons")
    }
}
