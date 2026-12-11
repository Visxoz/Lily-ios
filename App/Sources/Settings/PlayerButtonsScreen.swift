import SwiftUI
import YTMCore

struct PlayerButtonsScreen: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let buttons = app.settings.value.playerButtons
        let full = buttons.count == Settings.maxPlayerButtons
        SettingScreen(title: "Player buttons") {
            Text("Up to \(Settings.maxPlayerButtons) buttons fit on the player. The rest, bar AirPlay and Cast, are in its More menu.")
                .settingNote()
            ForEach(PlayerAction.allCases, id: \.self) { action in
                let on = buttons.contains(action)
                let detail: LocalizedStringResource? = switch action {
                case .airPlay: "Off, it is in Control Centre alone, as a menu can't hold it."
                case .cast: "Off, casting can't start from the menu, as it can't hold the list of devices."
                default: nil
                }
                ToggleRow(
                    label: "\(action.name)",
                    detail: detail,
                    isOn: Binding { on } set: { _ in app.settings.value.togglePlayerButton(action) }
                )
                .disabled(full && !on)
            }
        }
    }
}
