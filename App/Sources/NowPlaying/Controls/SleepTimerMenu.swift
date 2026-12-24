import SwiftUI
import YTMCore
import YTMPlayback

/// The player's button, or with `inMenu` a submenu of its menu
struct SleepTimerMenu: View {
    private static let minutes = [15, 30, 45, 60]
    private static let songs = [2, 3, 5, 10]
    private static let extraMinutes = 10

    var inMenu = false

    @Environment(AppModel.self) private var app

    var body: some View {
        let player = app.player
        let timer = player.sleepTimer
        let status = status(timer)
        let value = status ?? String(localized: "Off")
        Menu {
            if let status {
                Section(status) {
                    if case .at(let date) = timer {
                        Button("Add \(Self.extraMinutes) minutes") {
                            player.setSleepTimer(.at(date.addingTimeInterval(Double(Self.extraMinutes) * 60)))
                        }
                    }
                    Button("Turn off") { player.setSleepTimer(nil) }
                }
            }
            ForEach(Self.minutes, id: \.self) { minutes in
                Button("\(minutes) minutes") { player.setSleepTimer(.at(.now.addingTimeInterval(Double(minutes) * 60))) }
            }
            Button("Custom…") { app.present(.sleepTimer) }
            Button("End of song") { player.setSleepTimer(.endOfSong) }
            ForEach(Self.songs, id: \.self) { songs in
                Button("\(songs) songs") { player.setSleepTimer(.songs(songs)) }
            }
        } label: {
            if inMenu {
                // The button's dot can't show in a menu
                Text(PlayerAction.sleepTimer.name)
                Text(value)
            } else {
                IconLabel(icon: .bedtime, size: 44, iconSize: 22, active: timer != nil)
            }
        }
        // Top to bottom, whichever way it opens
        .menuOrder(.fixed)
        .accessibilityLabel(PlayerAction.sleepTimer.name)
        .accessibilityValue(value)
    }

    private func status(_ timer: SleepTimer?) -> String? {
        switch timer {
        case .at(let date): String(localized: "Pauses at \(date.formatted(date: .omitted, time: .shortened))")
        case .songs(1): String(localized: "Stops at the end of this song")
        case .songs(let left): String(localized: "Stops after this song and \(left - 1) more")
        case nil: nil
        }
    }
}
